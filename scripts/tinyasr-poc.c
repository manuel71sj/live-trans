// LiveTrans 앱에 링크하지 않는 TinyASR C API 검증용 실행 파일.
#include <stdio.h>
#include <string.h>
#include <tinyasr.h>

static int emit(const char *json) {
    return !json || strcmp(json, "[]") == 0 || puts(json) != EOF;
}

static int drain(tinyasr_file *file) {
    const char *json;
    while ((json = tinyasr_file_next(file))) {
        if (!emit(json)) return 0;
    }
    return 1;
}

static int transcribe(FILE *input, tinyasr_session *session, tinyasr_file *file) {
    float pcm[3200]; // 16 kHz에서 200 ms. 독립 실험에서는 실시간 재생 속도로 제한하지 않는다.
    int fed = 0;
    size_t bytes;
    while ((bytes = fread(pcm, 1, sizeof pcm, input)) != 0) {
        if (bytes % sizeof *pcm != 0) {
            fputs("PCM의 마지막 Float32 샘플이 잘렸습니다.\n", stderr);
            return 0;
        }
        size_t frames = bytes / sizeof *pcm;
        if (session) {
            if (!emit(tinyasr_session_push(session, pcm, frames))) return 0;
        } else {
            tinyasr_file_push(file, pcm, frames);
            if (!drain(file)) return 0;
        }
        fed = 1;
    }
    if (ferror(input) || !fed) {
        fputs("PCM을 읽지 못했거나 입력이 비어 있습니다.\n", stderr);
        return 0;
    }
    if (session) return emit(tinyasr_session_finish(session));
    tinyasr_file_finish(file);
    return drain(file);
}

int main(int argc, char **argv) {
    if (argc != 6 || (strcmp(argv[1], "stream") && strcmp(argv[1], "file"))) {
        fprintf(stderr, "사용법: %s stream|file MODEL.tzf VAD.onnx LANG INPUT.pcm\n"
                        "입력: 16 kHz 모노 Float32 little-endian raw PCM\n", argv[0]);
        return 2;
    }
    const int stream = strcmp(argv[1], "stream") == 0;
    FILE *input = fopen(argv[5], "rb");
    if (!input) {
        perror(argv[5]);
        return 1;
    }
    setvbuf(stdout, NULL, _IOLBF, 0);
    char error[512] = {0};
    tinyasr_models *models = tinyasr_load_file(argv[2], argv[3], error, sizeof error);
    if (!models) {
        fprintf(stderr, "TinyASR 모델 로드 실패: %s\n", error);
        fclose(input);
        return 1;
    }

    tinyasr_session *session = NULL;
    tinyasr_file *file = NULL;
    if (stream) {
        session = tinyasr_session_new(models, argv[4], NULL, 0, 0, error, sizeof error);
    } else {
        file = tinyasr_file_new(models, argv[4], 0, error, sizeof error);
    }
    int ok = 0;
    if (session || file) {
        ok = transcribe(input, session, file) && fflush(stdout) == 0;
    } else {
        fprintf(stderr, "TinyASR 전사 시작 실패: %s\n", error);
    }
    tinyasr_session_free(session);
    tinyasr_file_free(file);
    tinyasr_free(models);
    fclose(input);
    return ok ? 0 : 1;
}
