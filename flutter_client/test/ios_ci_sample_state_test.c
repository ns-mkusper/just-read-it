#include <assert.h>
#include <math.h>

#include "../vendor/just_audio/darwin/just_audio/Sources/just_audio/JriCiSampleState.h"

int main(void) {
    assert(JriCiSampleStateMatches(0.0f, 0, 0.0f, 0));
    assert(JriCiSampleStateMatches(0.0f, 1, 0.0f, 1));
    assert(JriCiSampleStateMatches(1.5f, 2, 1.5f, 2));
    assert(!JriCiSampleStateMatches(1.0f, 2, 0.0f, 2));
    assert(!JriCiSampleStateMatches(1.0f, 2, 1.0f, 1));
    assert(!JriCiSampleStateMatches(NAN, 2, NAN, 2));
    assert(!JriCiSampleStateMatches(INFINITY, 2, INFINITY, 2));
    assert(!JriCiSampleStateMatches(0.0f, -1, 0.0f, -1));
    assert(!JriCiSampleStateMatches(0.0f, 3, 0.0f, 3));
    return 0;
}
