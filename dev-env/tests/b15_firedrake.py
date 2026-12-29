"""B15: a Poisson problem with a known solution in Firedrake, and the derivative through its solve.

On the unit square, -Laplacian u = m with u = 0 on x = 0 and x = 1 and no flux through y = 0 and y = 1.
By hand: u = m x (1 - x) / 2, which quadratic elements represent exactly, J = (integral of u^2) / 2 = m^2 / 240,
dJ/dm = m / 120, and J(m + h) - J(m) - h dJ/dm = h^2 / 240.
"""

import argparse
import os
import shutil
import sys
from pathlib import Path
from typing import Annotated

import numpy as np

# Split the test's own arguments from the PETSc options that Firedrake reads from the command line
_parser_ = argparse.ArgumentParser()
_parser_.add_argument("--ranks", type=int, required=True, help="Expected number of MPI processes")
_parser_.add_argument("--adjoint", action="store_true", help="Also check the derivative")
_arguments_, _petscOptions_ = _parser_.parse_known_args()
sys.argv = [sys.argv[0]] + _petscOptions_

import firedrake as fd
import firedrake.adjoint as fda

from common import librariesOutsideStore

# Declared before the first run
ERROR_TOLERANCE = 1e-10
SOURCE = 2.0
CELLS = 8
STEPS = [0.1, 0.05, 0.025, 0.0125, 0.00625]
FIRST_ORDER_RANGE = (0.99, 1.05)
SECOND_ORDER_RANGE = (1.99, 2.01)

# Direct solver, so that the error is not that of an iteration
SOLVER_PARAMETERS = {
    "ksp_type": "preonly",
    "pc_type": "lu",
    "pc_factor_mat_solver_type": "mumps",
}


def solvePoisson(
    source: Annotated[
        fd.Function,
        "Constant right-hand side m, a function in the Real space",
    ],
) -> tuple[fd.Function, fd.LinearVariationalSolver]:
    """Assemble and solve the problem and return the solution and its solver."""
    # Continuous quadratic elements on the mesh of the right-hand side
    _space_ = fd.FunctionSpace(source.function_space().mesh(), "CG", 2)
    _trial_ = fd.TrialFunction(_space_)
    _test_ = fd.TestFunction(_space_)

    # Boundary parts 1 and 2 are x = 0 and x = 1; no flux on the others needs no term
    _boundary_ = fd.DirichletBC(_space_, 0.0, (1, 2))
    _solution_ = fd.Function(_space_)
    _problem_ = fd.LinearVariationalProblem(
        fd.inner(fd.grad(_trial_), fd.grad(_test_)) * fd.dx,
        source * _test_ * fd.dx,
        _solution_,
        bcs=_boundary_,
    )
    _solver_ = fd.LinearVariationalSolver(_problem_, solver_parameters=SOLVER_PARAMETERS)
    _solver_.solve()

    return _solution_, _solver_


def relativeDifference(
    computed: Annotated[
        float,
        "Computed value",
    ],
    expected: Annotated[
        float,
        "Value derived by hand, not zero",
    ],
) -> float:
    """Return |computed - expected| / |expected|."""
    return abs(float(computed) - expected) / abs(expected)


def checkSolve(
    source: Annotated[
        fd.Function,
        "Right-hand side of value SOURCE",
    ],
    solution: Annotated[
        fd.Function,
        "Computed solution",
    ],
    solver: Annotated[
        fd.LinearVariationalSolver,
        "Solver that computed it",
    ],
    ranks: Annotated[
        int,
        "Expected number of MPI processes",
    ],
) -> None:
    """Assert the number of processes, the solver used and the global error."""
    ## Step 1. The work is shared by the expected number of processes
    _mesh_ = source.function_space().mesh()
    _cells_ = _mesh_.comm.allgather(_mesh_.cell_set.size)
    fd.PETSc.Sys.Print("processes:", _mesh_.comm.size, "cells per process:", _cells_)
    assert (_mesh_.comm.size == ranks), f"{_mesh_.comm.size} processes, expected {ranks}"
    assert (min(_cells_) > 0), f"a process without cells: {_cells_}"

    # Vertices and edge midpoints of the triangles
    _unknowns_ = solution.function_space().dim()
    assert (_unknowns_ == (((2 * CELLS) + 1) ** 2)), f"{_unknowns_} unknowns"


    ## Step 2. The declared solver ran and converged
    _ksp_ = solver.snes.getKSP()
    _factor_ = _ksp_.getPC().getFactorSolverType()
    assert (_ksp_.getConvergedReason() > 0), f"converged reason {_ksp_.getConvergedReason()}"
    assert (_factor_ == "mumps"), f"factor solver {_factor_}"


    ## Step 3. The solution is the analytic field
    # Integrals over the whole mesh, summed over the processes
    _x_, _ = fd.SpatialCoordinate(_mesh_)
    _exact_ = SOURCE * _x_ * (1.0 - _x_) / 2.0
    _error_ = np.sqrt(
        fd.assemble(((solution - _exact_) ** 2) * fd.dx) / fd.assemble((_exact_**2) * fd.dx)
    )
    fd.PETSc.Sys.Print("relative L2 error:", repr(float(_error_)), "tolerance:", ERROR_TOLERANCE)
    assert (_error_ < ERROR_TOLERANCE), f"relative L2 error {_error_}"

    # And its integral is the number derived by hand
    _functional_ = relativeDifference(fd.assemble(0.5 * (solution**2) * fd.dx), (SOURCE**2) / 240.0)
    fd.PETSc.Sys.Print("relative error of J:", repr(_functional_))
    assert (_functional_ < ERROR_TOLERANCE), f"relative error of J {_functional_}"


def checkAdjoint(
    source: Annotated[
        fd.Function,
        "Control m of value SOURCE",
    ],
) -> None:
    """Assert the derivative of J through the solve, and the order of its Taylor remainder."""
    ## Step 1. Record the solve and the functional, and differentiate
    fda.continue_annotation()
    _solution_, _ = solvePoisson(source)
    _functional_ = fd.assemble(0.5 * (_solution_**2) * fd.dx)
    fda.pause_annotation()
    _reduced_ = fda.ReducedFunctional(_functional_, fda.Control(source))

    # Action of the derivative on the direction 1
    _direction_ = fd.Function(source.function_space(), val=1.0)
    _derivative_ = float(fd.assemble(fd.action(_reduced_.derivative(), _direction_)))
    _error_ = relativeDifference(_derivative_, SOURCE / 120.0)
    print("derivative:", repr(_derivative_), "relative error:", repr(_error_))
    assert (_error_ < ERROR_TOLERANCE), f"relative error of the derivative {_error_}"


    ## Step 2. Solve again for every perturbed source
    _base_ = float(_functional_)
    _changes_ = []
    for _step_ in STEPS:
        _perturbed_ = float(_reduced_(fd.Function(source.function_space(), val=(SOURCE + _step_))))
        _error_ = relativeDifference(_perturbed_, ((SOURCE + _step_) ** 2) / 240.0)
        assert (_error_ < ERROR_TOLERANCE), f"relative error of J at step {_step_}: {_error_}"
        _changes_.append(_perturbed_ - _base_)


    ## Step 3. The remainder is of second order with the derivative, and of first order without it
    _steps_ = np.array(STEPS)
    for _name_, _remainders_, (_low_, _high_) in (
        ("without derivative", np.abs(_changes_), FIRST_ORDER_RANGE),
        ("with derivative", np.abs(_changes_ - (_steps_ * _derivative_)), SECOND_ORDER_RANGE),
    ):
        _orders_ = np.diff(np.log(_remainders_)) / np.diff(np.log(_steps_))
        print("orders", _name_ + ":", _orders_.tolist())
        assert np.all((_orders_ >= _low_) & (_orders_ <= _high_)), f"orders {_name_}: {_orders_}"


def checkLibraries() -> None:
    """Assert one PETSc and one MPI, those of the shell, and kernels compiled into this run's cache."""
    ## Step 1. PETSc and MPI
    # Files mapped into this process
    with open("/proc/self/maps") as _maps_:
        _files_ = {_line_.split(maxsplit=5)[-1].strip() for _line_ in _maps_}

    # The package that mpiexec comes from: <package>/bin/mpiexec
    _mpi_ = Path(shutil.which("mpiexec")).resolve().parents[1]
    for _name_, _package_ in (("libpetsc.so", Path(os.environ["PETSC_DIR"])), ("libmpi.so", _mpi_)):
        _loaded_ = {Path(_file_).resolve() for _file_ in _files_ if (f"/{_name_}" in _file_)}
        assert (_loaded_ == {(_package_ / "lib" / _name_).resolve()}), f"{_name_}: {_loaded_}"


    ## Step 2. Compiled kernels
    # Everything that is not from the Nix store must be a kernel of this run
    _kernels_ = librariesOutsideStore()
    _cache_ = f"{Path.home()}/.cache/pyop2/"
    assert (len(_kernels_) > 0), "no compiled kernel is loaded"
    assert all(_kernel_.startswith(_cache_) for _kernel_ in _kernels_), f"not in {_cache_}: {_kernels_}"
    print("compiled kernels loaded:", len(_kernels_))


def main() -> None:
    """Run the checks; a failed one ends the program with an error on every process."""
    # The kernels must be compiled in this run, not found
    _cacheIsCold_ = not (Path.home() / ".cache" / "pyop2").exists()
    assert all(fd.COMM_WORLD.allgather(_cacheIsCold_)), "the kernel cache is not empty"

    # Solve without recording
    fda.pause_annotation()
    _mesh_ = fd.UnitSquareMesh(CELLS, CELLS)
    _source_ = fd.Function(fd.FunctionSpace(_mesh_, "R", 0), val=SOURCE)
    _solution_, _solver_ = solvePoisson(_source_)
    checkSolve(_source_, _solution_, _solver_, _arguments_.ranks)

    # Differentiate through a recorded solve
    if _arguments_.adjoint:
        checkAdjoint(_source_)

    checkLibraries()
    fd.COMM_WORLD.barrier()
    fd.PETSc.Sys.Print("B15", "PASS")


if (__name__ == "__main__"):
    main()
