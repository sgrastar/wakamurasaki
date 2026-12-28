#include "cblas_shim.h"
#include <Accelerate/Accelerate.h>

void wakamurasaki_sgemv(
    int rows,
    int cols,
    const float *matrix,
    const float *vector,
    float *output
) {
    cblas_sgemv(
        CblasRowMajor,
        CblasNoTrans,
        rows,
        cols,
        1.0f,
        matrix,
        cols,
        vector,
        1,
        0.0f,
        output,
        1
    );
}
