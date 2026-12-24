#pragma once
#include <whisper.h>

// Keep whisper.cpp's version-specific parameter structs inside the C interface.
static inline struct whisper_context * palm_load(void *bytes, size_t count) {
    return whisper_init_from_buffer_with_params_no_state(bytes, count, whisper_context_default_params());
}

static inline int palm_decode(struct whisper_context *context, struct whisper_state *state,
                              const float *pcm, int count, const char *language,
                              ggml_abort_callback abort_requested, void *job) {
    struct whisper_full_params options = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    options.language = language;
    options.no_context = true;
    options.no_timestamps = true;
    options.print_special = false;
    options.print_progress = false;
    options.print_realtime = false;
    options.print_timestamps = false;
    options.abort_callback = abort_requested;
    options.abort_callback_user_data = job;
    return whisper_full_with_state(context, state, options, pcm, count);
}
