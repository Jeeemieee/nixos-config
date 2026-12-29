"""B17: supermeshing between two meshes in Firedrake, against values derived by hand.

The unit square is cut into 3 x 3 cells (mesh A) and 4 x 5 cells (mesh B), each of two triangles; neither refines the
other. An entry of the mixed mass matrix M is the integral of a basis function of B times one of A.
Mass:       the basis functions of each space sum to 1, so the entries sum to the area, 1; linear elements represent
            x and y exactly, so y_B^T M x_A is the integral of x y, 1/4.
Projection: quadratic elements represent x y exactly on both meshes, so its projection from A onto B is x y itself.
"""

import argparse
import sys
from pathlib import Path
from typing import Annotated

import numpy as np

# Split the test's own arguments from the PETSc options that Firedrake reads from the command line
_parser_ = argparse.ArgumentParser()
_parser_.add_argument("--case", choices=["mass", "projection"], required=True, help="Operation to check")
_arguments_, _petscOptions_ = _parser_.parse_known_args()
sys.argv = [sys.argv[0]] + _petscOptions_

import firedrake as fd
from firedrake.supermeshing import assemble_mixed_mass_matrix

# Declared before the first run
ERROR_TOLERANCE = 1e-12
CELLS_A = (3, 3)
CELLS_B = (4, 5)

# Direct solver: the default of project stops at a relative residual of 1e-8
SOLVER_PARAMETERS = {
    "ksp_type": "preonly",
    "pc_type": "lu",
    "pc_factor_mat_solver_type": "mumps",
}


def checkValue(
    name: Annotated[
        str,
        "Name of the checked quantity",
    ],
    computed: Annotated[
        float,
        "Computed value",
    ],
    expected: Annotated[
        float,
        "Value derived by hand",
    ],
) -> None:
    """Assert that the absolute error is below the tolerance."""
    _error_ = abs(float(computed) - expected)
    print(f"{name}:", repr(float(computed)), "absolute error:", repr(_error_), "tolerance:", ERROR_TOLERANCE)
    assert (_error_ < ERROR_TOLERANCE), f"{name}: absolute error {_error_}"


def checkMass(
    meshA: Annotated[
        fd.MeshGeometry,
        "Mesh of the columns",
    ],
    meshB: Annotated[
        fd.MeshGeometry,
        "Mesh of the rows",
    ],
) -> None:
    """Assert the size and two integrals of the mixed mass matrix of linear elements."""
    ## Step 1. Assemble the matrix between the two meshes
    _spaceA_ = fd.FunctionSpace(meshA, "CG", 1)
    _spaceB_ = fd.FunctionSpace(meshB, "CG", 1)
    _matrix_ = assemble_mixed_mass_matrix(_spaceA_, _spaceB_)

    # One row per vertex of B and one column per vertex of A
    _size_ = tuple(((_x_ + 1) * (_y_ + 1)) for _x_, _y_ in (CELLS_B, CELLS_A))
    print("size:", _matrix_.getSize(), "expected:", _size_)
    assert (_matrix_.getSize() == _size_), f"size {_matrix_.getSize()}"


    ## Step 2. Compare with the integrals derived by hand
    checkValue("sum of the entries", _matrix_.getValuesCSR()[2].sum(), 1.0)

    # Coefficients of x on A and of y on B
    _xA_ = fd.Function(_spaceA_).interpolate(fd.SpatialCoordinate(meshA)[0])
    _yB_ = fd.Function(_spaceB_).interpolate(fd.SpatialCoordinate(meshB)[1])
    with _xA_.dat.vec_ro as _x_, _yB_.dat.vec_ro as _y_:
        _product_ = _matrix_.createVecLeft()
        _matrix_.mult(_x_, _product_)
        checkValue("integral of x y", _product_.dot(_y_), 0.25)


def checkProjection(
    meshA: Annotated[
        fd.MeshGeometry,
        "Mesh of the given function",
    ],
    meshB: Annotated[
        fd.MeshGeometry,
        "Mesh that it is projected onto",
    ],
) -> None:
    """Assert that the projection of x y between quadratic elements is x y."""
    # The function is exact on A
    _x_, _y_ = fd.SpatialCoordinate(meshA)
    _source_ = fd.Function(fd.FunctionSpace(meshA, "CG", 2)).interpolate(_x_ * _y_)

    # Projected, not interpolated, onto B
    _projected_ = fd.project(_source_, fd.FunctionSpace(meshB, "CG", 2), solver_parameters=SOLVER_PARAMETERS)

    # Global error against the analytic field on B
    _x_, _y_ = fd.SpatialCoordinate(meshB)
    _error_ = np.sqrt(fd.assemble(((_projected_ - (_x_ * _y_)) ** 2) * fd.dx))
    checkValue("L2 error of the projection", _error_, 0.0)


def main() -> None:
    """Run one case; a failed assertion ends the program with an error."""
    # The kernels must be compiled in this run, not found
    assert not (Path.home() / ".cache" / "pyop2").exists(), "the kernel cache is not empty"

    _check_ = {"mass": checkMass, "projection": checkProjection}[_arguments_.case]
    _check_(fd.UnitSquareMesh(*CELLS_A), fd.UnitSquareMesh(*CELLS_B))
    print("B17", _arguments_.case, "PASS")


if (__name__ == "__main__"):
    main()
