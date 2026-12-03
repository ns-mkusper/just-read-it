#include <stddef.h>
#include <string.h>
#include "flite.h"

/* Replay Flite's own tokenizer to recover byte ranges; the Token relation's
 * file_pos is a read-ahead position, not a token start. Return failure if the
 * replay does not match the synthesized relation exactly. */
int jri_flite_token_timings(cst_utterance *utterance, const char *text,
                            void (*emit)(void *, size_t, size_t, float, float),
                            void *context)
{
    cst_relation *relation = utt_relation(utterance, "Token");
    if (!relation) return 0;
    cst_item *token_item = relation_head(relation);
    cst_tokenstream *stream = ts_open_string(
        text,
        get_param_string(utterance->features, "text_whitespace", NULL),
        get_param_string(utterance->features, "text_singlecharsymbols", NULL),
        get_param_string(utterance->features, "text_prepunctuation", NULL),
        get_param_string(utterance->features, "text_postpunctuation", NULL));
    if (!stream) return 0;
    size_t text_length = strlen(text);
    int valid = 1;
    while (!ts_eof(stream)) {
        const char *name = ts_get(stream);
        size_t length = strlen(name);
        if (!length) continue;
        size_t prefix = stream->prepunctuation ? strlen(stream->prepunctuation) : 0;
        if (stream->token_pos < 0 || (size_t)stream->token_pos > text_length ||
            prefix > text_length - (size_t)stream->token_pos) {
            valid = 0;
            break;
        }
        size_t start = (size_t)stream->token_pos + prefix;
        if (!token_item || length > text_length - start ||
            memcmp(text + start, name, length) != 0 ||
            strcmp(item_feat_string(token_item, "name"), name) != 0) {
            valid = 0;
            break;
        }

        cst_item *first = NULL, *last = NULL;
        int complete = 1;
        for (cst_item *word = item_daughter(token_item); word; word = item_next(word)) {
            cst_item *begin = path_to_item(word, "R:SylStructure.daughter.daughter.R:Segment");
            cst_item *end = path_to_item(word, "R:SylStructure.daughtern.daughtern.R:Segment");
            if (!begin || !end) { complete = 0; break; }
            if (!first) first = begin;
            last = end;
        }
        if (complete && first && last && item_feat_present(last, "end")) {
            cst_item *previous = item_prev(first);
            if (!previous || item_feat_present(previous, "end")) {
                float begin = previous ? item_feat_float(previous, "end") : 0.0f;
                emit(context, start, start + length, begin, item_feat_float(last, "end"));
            }
        }
        token_item = item_next(token_item);
    }
    if (token_item) valid = 0;
    ts_close(stream);
    return valid;
}
