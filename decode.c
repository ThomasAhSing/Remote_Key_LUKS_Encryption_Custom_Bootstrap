/* PNG LSB decoder. Build instructions: decode_lsb_BUILD.txt.
 * No gamma correction, compositing, or color conversion of RGB/RGBA samples.
 */
#include <png.h>
#include <setjmp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define KEY_BYTES 64u
#define KEY_BITS (KEY_BYTES * 8u)
#define MAX_IMAGE_BYTES ((size_t)64u * 1024u * 1024u)

/* Independently callable with dummy channel samples. No PNG dependency in
 * this function. Returns 0 on success, -1 for insufficient samples, -2 for
 * non-hex output. The caller must only emit output on success.
 */
int extract_lsb(const unsigned char *samples, size_t count,
                unsigned char output[KEY_BYTES])
{
    size_t byte, bit;
    if (count < KEY_BITS)
        return -1;
    for (byte = 0; byte < KEY_BYTES; ++byte) {
        unsigned int value = 0;
        for (bit = 0; bit < 8; ++bit)
            value = (value << 1) | (samples[byte * 8 + bit] & 1u);
        output[byte] = (unsigned char)value;
    }
    for (byte = 0; byte < KEY_BYTES; ++byte) {
        unsigned char c = output[byte];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
              (c >= 'A' && c <= 'F')))
            return -2;
    }
    return 0;
}

struct png_reader {
    FILE *file;
    png_structp png;
    png_infop info;
    png_bytep pixels;
    png_bytepp rows;
};

static void png_failure(png_structp png, png_const_charp message)
{
    fprintf(stderr, "Error reading image: %s\n", message);
    png_longjmp(png, 1);
}

static void png_warning_message(png_structp png, png_const_charp message)
{
    (void)png;
    fprintf(stderr, "PNG warning: %s\n", message);
}

static void destroy_reader(struct png_reader *reader)
{
    if (reader->png)
        png_destroy_read_struct(&reader->png, &reader->info, NULL);
    free(reader->rows);
    free(reader->pixels);
    if (reader->file)
        fclose(reader->file);
    free(reader);
}

static int read_png_samples(const char *path, int include_alpha,
                            unsigned char samples[KEY_BITS])
{
    /* Heap-owned state remains valid after libpng's longjmp error handling. */
    struct png_reader *reader = calloc(1, sizeof(*reader));
    png_uint_32 height, y;
    size_t rowbytes, total;
    int depth, color;

    if (!reader) {
        fprintf(stderr, "Error: out of memory.\n");
        return 1;
    }
    reader->file = fopen(path, "rb");
    if (!reader->file) {
        fprintf(stderr, "Error reading image: ");
        perror(path);
        destroy_reader(reader);
        return 1;
    }
    reader->png = png_create_read_struct(PNG_LIBPNG_VER_STRING, NULL,
                                         png_failure, png_warning_message);
    if (!reader->png) {
        fprintf(stderr, "Error: could not initialize PNG decoder.\n");
        destroy_reader(reader);
        return 1;
    }
    if (setjmp(png_jmpbuf(reader->png))) {
        destroy_reader(reader);
        return 1;
    }
    reader->info = png_create_info_struct(reader->png);
    if (!reader->info)
        png_error(reader->png, "could not allocate PNG metadata");

    png_init_io(reader->png, reader->file);
    png_set_user_limits(reader->png, 16384, 16384);
    png_read_info(reader->png, reader->info);
    depth = png_get_bit_depth(reader->png, reader->info);
    color = png_get_color_type(reader->png, reader->info);
    if (depth == 16)
        png_error(reader->png, "unsupported image mode: expected 8-bit channels");
    if (color == PNG_COLOR_TYPE_PALETTE) {
        png_set_palette_to_rgb(reader->png);
        if (include_alpha && png_get_valid(reader->png, reader->info, PNG_INFO_tRNS))
            png_set_tRNS_to_alpha(reader->png);
    } else if (color == PNG_COLOR_TYPE_GRAY && depth < 8) {
        png_set_expand_gray_1_2_4_to_8(reader->png);
    }
    /* Alpha stores transparency, not a color channel. The supplied encoder
     * used RGB even though the PNG is RGBA. Include alpha only when requested.
     * Stripping alpha does not composite or change the RGB sample values.
     */
    if (!include_alpha && (color & PNG_COLOR_MASK_ALPHA))
        png_set_strip_alpha(reader->png);
    png_set_interlace_handling(reader->png);
    png_read_update_info(reader->png, reader->info);
    rowbytes = png_get_rowbytes(reader->png, reader->info);
    height = png_get_image_height(reader->png, reader->info);
    if (!rowbytes || !height || rowbytes > MAX_IMAGE_BYTES / height)
        png_error(reader->png, "decoded image exceeds the 64 MiB memory limit");
    total = rowbytes * height;
    if (total < KEY_BITS)
        png_error(reader->png, "not enough channel samples for 64 bytes");
    if ((size_t)height > MAX_IMAGE_BYTES / sizeof(*reader->rows))
        png_error(reader->png, "row table is too large");
    reader->pixels = calloc(total, 1);
    reader->rows = malloc((size_t)height * sizeof(*reader->rows));
    if (!reader->pixels || !reader->rows)
        png_error(reader->png, "out of memory");
    for (y = 0; y < height; ++y)
        reader->rows[y] = reader->pixels + (size_t)y * rowbytes;
    png_read_image(reader->png, reader->rows);
    png_read_end(reader->png, reader->info);
    memcpy(samples, reader->pixels, KEY_BITS);
    destroy_reader(reader);
    return 0;
}

#ifndef LSB_NO_MAIN
int main(int argc, char **argv)
{
    unsigned char samples[KEY_BITS], output[KEY_BYTES];
    const char *path;
    int include_alpha = 0;
    int result;
    if (argc == 2 && (!strcmp(argv[1], "--help") || !strcmp(argv[1], "-h"))) {
        printf("Usage: %s [--include-alpha] IMAGE_PATH\n", argv[0]);
        return 0;
    }
    if (argc == 3 && !strcmp(argv[1], "--include-alpha")) {
        include_alpha = 1;
        path = argv[2];
    } else if (argc == 2 && strcmp(argv[1], "--include-alpha")) {
        path = argv[1];
    } else {
        fprintf(stderr, "Usage: %s [--include-alpha] IMAGE_PATH\n", argv[0]);
        return 2;
    }
    if (read_png_samples(path, include_alpha, samples))
        return 1;
    result = extract_lsb(samples, sizeof(samples), output);
    if (result) {
        fprintf(stderr, "Error: extracted bytes are not 64 hexadecimal ASCII "
                "characters. Check channel order, alpha usage, and bit order.\n");
        return 1;
    }
    if (fwrite(output, 1, KEY_BYTES, stdout) != KEY_BYTES || fflush(stdout)) {
        fprintf(stderr, "Error: could not write extracted key.\n");
        return 1;
    }
    return 0;
}
#endif
