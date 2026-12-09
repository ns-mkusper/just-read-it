#include <assert.h>
#include <string.h>

#include "../vendor/just_audio/darwin/just_audio/Sources/just_audio/JriCiSeekState.h"

static void fails_as(const JriCiSeekState *state, const char *expected) {
    const char *failure = JriCiSeekFailure(state);
    assert(failure != 0 && strcmp(failure, expected) == 0);
}

int main(void) {
    // Indexed seeks require the requested current item. The legacy first-item
    // path may switch items, but completion still requires identity and index.
    assert(JriCiSeekIndexValid(3, 5, 3, true));
    assert(!JriCiSeekIndexValid(3, 5, 2, true));
    assert(JriCiSeekIndexValid(0, 5, 3, false));
    assert(!JriCiSeekIndexValid(-1, 5, 3, false));
    assert(!JriCiSeekIndexValid(5, 5, 5, false));
    assert(!JriCiSeekIndexValid((int64_t)INT_MAX + 1, UINT64_MAX, 0, false));
    assert(JriCiSeekSameItem(3, 5, 3, true, true));
    assert(!JriCiSeekSameItem(3, 5, 2, true, true));
    assert(!JriCiSeekSameItem(3, 3, 3, true, true));
    assert(!JriCiSeekSameItem(3, 5, 3, false, true));
    assert(!JriCiSeekSameItem(3, 5, 3, true, false));

    JriCiSeekState state = {0};
    JriCiSeekResolution resolution = {0};
    assert(JriCiSeekClaimResolution(&resolution));
    assert(!JriCiSeekClaimResolution(&resolution));
    assert(JriCiSeekFailure(&state) == 0);
    // A valid CI preparation rejected before it can issue a native seek must
    // not later permit the recorder to arm as though it had been confirmed.
    JriCiSeekMarkUnconfirmed(&state);
    fails_as(&state, "seek_unconfirmed");
    JriCiSeekNewSource(&state);

    // Timeout/cancellation resolves the operation once; a late AV callback
    // must not replace the failed outcome or deliver another result.
    JriCiSeekResolution timeout = {0};
    JriCiSeekTicket timedOut = JriCiSeekBegin(&state);
    assert(JriCiSeekClaimResolution(&timeout));
    JriCiSeekFinish(&state, timedOut, false);
    fails_as(&state, "seek_cancelled");
    assert(!JriCiSeekClaimResolution(&timeout));
    fails_as(&state, "seek_cancelled");
    JriCiSeekNewSource(&state);

    // The explicit CI rewind waits for a target-item native completion.
    JriCiSeekTicket verified = JriCiSeekBegin(&state);
    fails_as(&state, "seek_pending");
    JriCiSeekFinish(&state, verified, true);
    assert(JriCiSeekFailure(&state) == 0);

    JriCiSeekTicket cancelled = JriCiSeekBegin(&state);
    fails_as(&state, "seek_pending");
    JriCiSeekFinish(&state, cancelled, false);
    fails_as(&state, "seek_cancelled");
    JriCiSeekTicket later = JriCiSeekBegin(&state);
    JriCiSeekFinish(&state, later, true);
    fails_as(&state, "seek_cancelled");

    JriCiSeekNewSource(&state);
    assert(JriCiSeekFailure(&state) == 0);
    JriCiSeekTicket current = JriCiSeekBegin(&state);
    JriCiSeekFinish(&state, cancelled, false);
    fails_as(&state, "seek_pending");
    JriCiSeekFinish(&state, current, true);
    assert(JriCiSeekFailure(&state) == 0);
    JriCiSeekFinish(&state, current, true);
    fails_as(&state, "seek_unconfirmed");

    JriCiSeekNewSource(&state);
    JriCiSeekTicket first = JriCiSeekBegin(&state);
    JriCiSeekTicket second = JriCiSeekBegin(&state);
    JriCiSeekFinish(&state, first, false);
    fails_as(&state, "seek_pending");
    JriCiSeekFinish(&state, second, true);
    fails_as(&state, "seek_unconfirmed");

    JriCiSeekNewSource(&state);
    first = JriCiSeekBegin(&state);
    second = JriCiSeekBegin(&state);
    JriCiSeekFinish(&state, second, true);
    fails_as(&state, "seek_unconfirmed");
    JriCiSeekFinish(&state, first, false);
    fails_as(&state, "seek_unconfirmed");

    JriCiSeekNewSource(&state);
    JriCiSeekTicket shortcut = JriCiSeekBegin(&state);
    JriCiSeekMarkUnconfirmed(&state);
    JriCiSeekFinish(&state, shortcut, true);
    fails_as(&state, "seek_unconfirmed");

    JriCiSeekNewSource(&state);
    JriCiSeekTicket old = JriCiSeekBegin(&state);
    JriCiSeekFinish(&state, old, true);
    JriCiSeekTicket newer = JriCiSeekBegin(&state);
    JriCiSeekFinish(&state, old, true);
    fails_as(&state, "seek_pending");
    JriCiSeekFinish(&state, newer, true);
    fails_as(&state, "seek_unconfirmed");
    return 0;
}
