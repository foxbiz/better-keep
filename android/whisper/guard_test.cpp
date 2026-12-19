#include "main.h"
#include "whisper.cpp/examples/dr_wav.h"
#include <fstream>
#include <string>

// A real WAV reaches whisper_full on the unguarded bridge. An invalid WAV
// would return before the null context is dereferenced and mask the crash.
int main() {
    std::ofstream("invalid.bin") << "bad model";
    drwav wav;
    drwav_data_format format{drwav_container_riff, DR_WAVE_FORMAT_PCM, 1, 16000, 16};
    short silence[16000] = {};
    if (!drwav_init_file_write(&wav, "sample.wav", &format, nullptr)) return 1;
    auto frames = drwav_write_pcm_frames(&wav, 16000, silence);
    if (drwav_uninit(&wav) != DRWAV_SUCCESS || frames != 16000) return 1;

    char body[] = R"({
        "@type":"getTextFromWavFile", "model":"invalid.bin", "audio":"sample.wav",
        "threads":6, "language":"auto", "is_verbose":false, "is_translate":false,
        "is_special_tokens":false, "is_no_timestamps":true, "split_on_word":true
    })";
    char *response = request(body);
    std::string result(response);
    delete[] response;
    return result.find("failed to load model") == std::string::npos;
}
