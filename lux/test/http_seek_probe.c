/* 0022 补丁回归探针:
 * 验证 FFmpeg libavformat/http.c 在 multiple_requests=1 下的两类修复:
 *   1. default short_seek_size=0 时，远距离 seek 不得因 AVERROR(ENOSYS) 无符号提升而触发
 *      整文件线性 drain（服务端统计总发送字节数）。
 *   2. 跨 host/port 302 重定向后，即使显式设置较大 short_seek_size，seek 回退至原始 uri
 *      时也不得复用连向 CDN 的 s->hd 向 CDN 发送源站路径。
 *
 * 用法:
 *   http_seek_probe <url> <seek_offset> <read_len> [short_seek_size]
 *
 * 退出码 0 = 读取成功且内容符合确定性字节模式 (offset & 0xFF); 非 0 = 失败。
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <libavformat/avio.h>
#include <libavutil/dict.h>
#include <libavutil/error.h>

static void print_av_error(const char *what, int err)
{
    char buf[256];
    av_strerror(err, buf, sizeof(buf));
    fprintf(stderr, "http_seek_probe: %s: %s (%d)\n", what, buf, err);
}

static int verify_pattern(const unsigned char *buf, int len, int64_t base_off)
{
    for (int i = 0; i < len; i++) {
        unsigned char expected = (unsigned char)(((base_off + i) * 31 + 7) & 0xFF);
        if (buf[i] != expected) {
            fprintf(stderr,
                    "http_seek_probe: byte mismatch at offset %lld: got 0x%02x want 0x%02x\n",
                    (long long)(base_off + i), buf[i], expected);
            return 0;
        }
    }
    return 1;
}

int main(int argc, char **argv)
{
    if (argc < 4) {
        fprintf(stderr, "usage: %s <url> <seek_offset> <read_len> [short_seek_size]\n", argv[0]);
        return 2;
    }

    const char *url = argv[1];
    int64_t seek_off = strtoll(argv[2], NULL, 10);
    int read_len = atoi(argv[3]);
    const char *short_seek_size = argc > 4 ? argv[4] : NULL;

    if (seek_off < 0 || read_len <= 0 || read_len > 65536) {
        fprintf(stderr, "http_seek_probe: invalid args seek_off=%lld read_len=%d\n",
                (long long)seek_off, read_len);
        return 2;
    }

    AVIOContext *io = NULL;
    AVDictionary *opts = NULL;
    av_dict_set(&opts, "multiple_requests", "1", 0);
    av_dict_set(&opts, "seekable", "1", 0);
    av_dict_set(&opts, "timeout", "5000000", 0);
    if (short_seek_size && short_seek_size[0])
        av_dict_set(&opts, "short_seek_size", short_seek_size, 0);

    int ret = avio_open2(&io, url, AVIO_FLAG_READ, NULL, &opts);
    av_dict_free(&opts);
    if (ret < 0) {
        print_av_error("avio_open2 failed", ret);
        return 1;
    }

    unsigned char head[16];
    ret = avio_read(io, head, (int)sizeof(head));
    if (ret != (int)sizeof(head) || !verify_pattern(head, ret, 0)) {
        fprintf(stderr, "http_seek_probe: initial read failed (ret=%d)\n", ret);
        avio_closep(&io);
        return 1;
    }

    int64_t pos = avio_seek(io, seek_off, SEEK_SET);
    if (pos != seek_off) {
        fprintf(stderr, "http_seek_probe: avio_seek(%lld) returned %lld\n",
                (long long)seek_off, (long long)pos);
        avio_closep(&io);
        return 1;
    }

    unsigned char *tail = malloc((size_t)read_len);
    if (!tail) {
        avio_closep(&io);
        return 1;
    }

    int got = 0;
    while (got < read_len) {
        ret = avio_read(io, tail + got, read_len - got);
        if (ret <= 0)
            break;
        got += ret;
    }

    int ok = (got == read_len) && verify_pattern(tail, got, seek_off);
    free(tail);
    avio_closep(&io);

    if (!ok) {
        fprintf(stderr, "http_seek_probe: post-seek read failed (got=%d want=%d)\n", got, read_len);
        return 1;
    }

    printf("http_seek_probe: PASS url=%s seek=%lld read=%d\n",
           url, (long long)seek_off, read_len);
    return 0;
}
