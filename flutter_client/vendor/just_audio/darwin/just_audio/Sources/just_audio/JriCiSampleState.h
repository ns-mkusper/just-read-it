#ifndef JRI_CI_SAMPLE_STATE_H
#define JRI_CI_SAMPLE_STATE_H

#include <math.h>
#include <stdbool.h>
#include <stdint.h>

static inline bool JriCiSampleStateMatches(float rateBefore, int64_t statusBefore,
                                           float rateAfter, int64_t statusAfter) {
    return isfinite(rateBefore) && isfinite(rateAfter) &&
           rateBefore == rateAfter && statusBefore == statusAfter &&
           statusBefore >= 0 && statusBefore <= 2;
}

#endif
