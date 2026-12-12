/* MKV zlib 压缩字幕实机回归探针:
 * 加载普通视频夹具并挂载含 ContentCompAlgo=0 (zlib) 压缩 S_TEXT/UTF8 字幕轨的 .mks/.mkv，
 * 断言 libmpv 的 demux_mkv 正常解压该轨道（不出现 "not been compiled with support for zlib"
 * 告警，且 sub-text 解出精确明文）。
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <mpv/client.h>

int main(int argc, char **argv)
{
    if (argc < 4) {
        fprintf(stderr, "usage: %s <video_mkv> <zlib_sub_mkv> <expected_text>\n", argv[0]);
        return 2;
    }

    const char *video_path = argv[1];
    const char *sub_path = argv[2];
    const char *expected = argv[3];

    mpv_handle *mpv = mpv_create();
    if (!mpv) {
        fprintf(stderr, "mpv_zlib_sub_probe: mpv_create failed\n");
        return 1;
    }

    mpv_request_log_messages(mpv, "warn");
    mpv_set_option_string(mpv, "config", "no");
    mpv_set_option_string(mpv, "terminal", "no");
    mpv_set_option_string(mpv, "vo", "null");
    mpv_set_option_string(mpv, "ao", "null");
    mpv_set_option_string(mpv, "sub-visibility", "yes");
    mpv_set_option_string(mpv, "sid", "auto");

    if (mpv_initialize(mpv) < 0) {
        fprintf(stderr, "mpv_zlib_sub_probe: mpv_initialize failed\n");
        mpv_destroy(mpv);
        return 1;
    }

    const char *cmd[] = {"loadfile", video_path, NULL};
    if (mpv_command(mpv, cmd) < 0) {
        fprintf(stderr, "mpv_zlib_sub_probe: loadfile failed\n");
        mpv_terminate_destroy(mpv);
        return 1;
    }

    int zlib_warn = 0;
    int matched = 0;
    int eof_or_err = 0;
    int sub_added = 0;
    int ticks = 0;

    while (!matched && !eof_or_err && ticks < 200) {
        mpv_event *ev = mpv_wait_event(mpv, 0.05);
        ticks++;
        if (ev->event_id == MPV_EVENT_FILE_LOADED && !sub_added) {
            const char *sub_cmd[] = {"sub-add", sub_path, "select", NULL};
            if (mpv_command(mpv, sub_cmd) < 0) {
                fprintf(stderr, "mpv_zlib_sub_probe: sub-add failed\n");
                eof_or_err = 1;
            }
            sub_added = 1;
        } else if (ev->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *msg = (mpv_event_log_message *)ev->data;
            if (msg && msg->text && strstr(msg->text, "zlib")) {
                fprintf(stderr, "mpv_zlib_sub_probe: [%s] %s",
                        msg->prefix ? msg->prefix : "?", msg->text);
                if (strstr(msg->text, "not been compiled with support for zlib"))
                    zlib_warn = 1;
            }
        } else if (ev->event_id == MPV_EVENT_END_FILE) {
            eof_or_err = 1;
        }

        char *sub = mpv_get_property_string(mpv, "sub-text");
        if (sub) {
            if (strstr(sub, expected)) {
                printf("mpv_zlib_sub_probe: decoded sub-text='%s'\n", sub);
                matched = 1;
            }
            mpv_free(sub);
        }
    }

    int64_t track_count = 0;
    mpv_get_property(mpv, "track-list/count", MPV_FORMAT_INT64, &track_count);
    mpv_terminate_destroy(mpv);

    if (zlib_warn) {
        fprintf(stderr, "mpv_zlib_sub_probe: FAIL (zlib unsupported warning logged)\n");
        return 1;
    }
    if (!matched) {
        fprintf(stderr, "mpv_zlib_sub_probe: FAIL (sub-text never matched '%s', tracks=%lld)\n",
                expected, (long long)track_count);
        return 1;
    }

    printf("PASS: libmpv MKV zlib-compressed subtitle decompressed (tracks=%lld)\n",
           (long long)track_count);
    return 0;
}
