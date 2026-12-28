#ifndef CBLAS_SHIM_H
#define CBLAS_SHIM_H

#ifdef __cplusplus
extern "C" {
#endif

void wakamurasaki_sgemv(
    int rows,
    int cols,
    const float *matrix,
    const float *vector,
    float *output
);

#ifdef __cplusplus
}
#endif

#endif
