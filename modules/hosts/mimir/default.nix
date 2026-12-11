# The laptop: Dell Precision 7680 (Intel i7-13850HX, NVIDIA RTX 3500 Ada)
{ config, ... }:
let
  inherit (config.flake) modules;
in
{
  flake.modules.nixos.host-mimir = {
    imports = [
      modules.nixos.workstation
      modules.nixos.login-password
      modules.nixos.disk
      modules.nixos.boot
      modules.nixos.secure-boot
      modules.nixos.laptop
      modules.nixos.nvidia-offload
      modules.nixos.displaylink
      modules.nixos.backup
      modules.nixos.workers
    ];

    networking.hostName = "mimir";
    # Required by ZFS, which refuses to import a pool last used by another host ID
    networking.hostId = "30d630f0";

    # hostSpec.disk.device is set by the installer (modules/install), for the disk that was confirmed by its serial number
    hostSpec.disk = {
      scratchUser = "jeeemieee";
      # For the 2 TB disk: 1863 GiB, of which about 1770 GiB is usable after the boot partition, swap and ZFS's own reserve
      # If every limit were reached while /home is at its reservation, about 20 GiB would be left
      # Each can be changed on the running system with `sudo zfs set <property>=<size> rpool/<dataset>`
      # /home reserves 450 GiB (150 in use on 2026-11-30) so that ~/workers can have 450: about 90 pyFiDiM workers hold a full copy of
      # the project with its history (about 1.7 GiB each), removed workers keep their folder for 7 days, and snapshots hold deleted data for 7
      homeReservation = "450G";
      nixQuota = "250G";
      scratchQuota = "600G";
      # Raised from 350 on 2026-12-03, when ~/workers filled and every worker stopped; new copies borrow the shared history
      workersQuota = "450G";
    };

    # Agent workers get their folders and scratch areas in the two datasets that nixos.disk declares for them (docs/WORKERS.md)
    hostSpec.workers = {
      user = "jeeemieee";
      # A removed worker's folder is kept for 7 days instead of the default 14: on 2026-12-10 removed pyFiDiM workers held 286 of
      # the 450 GiB. The server's backup keeps them longer; a restore from it was verified on 2026-12-11
      holdDays = 7;
      # 31 GiB: 4 for ZFS's cache, 6 for the desktop (which may swap), 1 for the kernel leave 20 for the workers
      totalMemory = "20G";
      # The user's numbers: every pi session counts as an agent, and jobs keep 12 GiB
      # About 17 sessions of 0.5 GB each outgrew 6 GiB on 2026-11-26 and the kernel stopped running sessions
      agentsMemory = "8G";
      # Idle sessions move to swap instead of being stopped; jobs never swap
      agentsSwap = "8G";
      # The jobs' budget overbooks the 12 GiB that totalMemory leaves them, because jobs reach their peaks briefly and
      # rarely together: on 2026-11-27 three jobs reserved 13.3 GiB at fair sizes (their record peaks 4.1-5.7 GiB) while
      # using 2.1, and all workers used 7.3 of 20. If jobs do use more at once, totalMemory still decides
      jobsMemory = "20G";
      # One session's peak: preparing a copy of pyFiDiM (600 MB of history) needs about 2 GB in one git process, plus the sender
      agentMemory = "4G";
      # Yield contended processors to the desktop: its default weight 100 gets five shares for the workers' one
      processorWeight = 20;
      # Eight jobs at once, two of them with several processes: most jobs use one processor, so five left most of the
      # 24 work processors idle (2026-11-19: 33.5 h of waiting against 47 h of running, at about 20 % processor use)
      slots = 8;
      parallelTokens = 2;
      # Leave queue slots for other sandboxes, and keep an ordinary job within two processors
      maxSlots = 2;
      jobProcessors = 2;
      # An acceptance run unpacks the tested commit and its history into the job's /tmp, which is memory
      # pyFiDiM needs 1137 MiB there (576 history, 561 files, measured 2026-11-16); the default of 1024 refuses it
      tmpfsMiB = {
        tmp = 2048;
        home = 1024;
        run = 64;
        shm = 1024;
      };
      # Performance cores 0 and 1 with both threads for timing jobs; the other six performance cores and the twelve efficiency cores for the rest
      timingCpus = "0-3";
      workCpus = "4-27";
    };

    hardware.cpu.intel.updateMicrocode = true;
    # Intel's thermal daemon, as on the Ubuntu install
    services.thermald.enable = true;
    # The 3Dconnexion SpaceMouse, through the free driver that Blender uses
    hardware.spacenavd.enable = true;
    # The system disk sits in a USB enclosure for now; without these the first boot stage does not find it there
    boot.initrd.availableKernelModules = [
      "usb_storage"
      "uas"
    ];
    boot.kernelModules = [ "kvm-intel" ];

    # From lspci: 00:02.0 Intel graphics, 01:00.0 NVIDIA
    hardware.nvidia.prime = {
      intelBusId = "PCI:0:2:0";
      nvidiaBusId = "PCI:1:0:0";
    };

    home-manager.users.jeeemieee.home.stateVersion = "26.05";
    system.stateVersion = "26.05";
  };
}
