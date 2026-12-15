package scale_test

import (
	"bytes"
	"encoding/binary"
	"hash/crc32"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"strings"
	"testing"

	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/scale"
)

func checkThumbnail(t *testing.T, width, height, wantWidth, wantHeight int, format string) {
	t.Helper()
	src := image.NewRGBA(image.Rect(0, 0, width, height))
	for y := range height {
		for x := range width {
			src.SetRGBA(x, y, color.RGBA{R: 240, G: 60, B: 30, A: 255})
		}
	}
	var input bytes.Buffer
	var err error
	if format == "jpeg" {
		err = jpeg.Encode(&input, src, nil)
	} else {
		err = png.Encode(&input, src)
	}
	if err != nil {
		t.Fatal(err)
	}
	result, w, h, err := scale.Thumbnail(&input)
	if err != nil {
		t.Fatal(err)
	}
	if w != wantWidth || h != wantHeight {
		t.Fatalf("size = %dx%d, want %dx%d", w, h, wantWidth, wantHeight)
	}
	out, err := png.Decode(bytes.NewReader(result))
	if err != nil {
		t.Fatal(err)
	}
	if out.Bounds().Dx() != w || out.Bounds().Dy() != h {
		t.Fatalf("PNG bounds = %v", out.Bounds())
	}
	r, g, b, a := out.At(w/2, h/2).RGBA()
	if r < 55000 || g < 10000 || b < 5000 || a != 65535 {
		t.Fatalf("lost image content: %d %d %d %d", r, g, b, a)
	}
}

func TestThumbnailBoundsTheLongEdgeAndKeepsTheAspect(t *testing.T) {
	checkThumbnail(t, 1024, 512, 256, 128, "png")
	checkThumbnail(t, 512, 1024, 128, 256, "jpeg")
	checkThumbnail(t, 1024, 1, 256, 1, "png")
}

func TestThumbnailLeavesASmallImageItsSize(t *testing.T) {
	checkThumbnail(t, 64, 32, 64, 32, "png")
}

func TestThumbnailRefusesNonImagesAndHugeHeaders(t *testing.T) {
	var input bytes.Buffer
	if err := png.Encode(&input, image.NewRGBA(image.Rect(0, 0, 1, 1))); err != nil {
		t.Fatal(err)
	}
	header := append([]byte(nil), input.Bytes()[:33]...)
	binary.BigEndian.PutUint32(header[16:20], 50000)
	binary.BigEndian.PutUint32(header[20:24], 50000)
	binary.BigEndian.PutUint32(header[29:33], crc32.ChecksumIEEE(header[12:29]))
	if _, err := png.DecodeConfig(bytes.NewReader(header)); err != nil {
		t.Fatalf("invalid test header: %v", err)
	}
	for _, body := range [][]byte{[]byte("not an image"), header} {
		if _, _, _, err := scale.Thumbnail(bytes.NewReader(body)); err == nil {
			t.Fatal("accepted invalid image")
		}
	}
	_, _, _, err := scale.Thumbnail(bytes.NewReader(header))
	if err == nil || !strings.Contains(err.Error(), "pixel") {
		t.Fatalf("huge header error = %v, want pixel limit rejection before decode", err)
	}
}

func TestThumbnailRefusesExtremeEdgesBeforeDecode(t *testing.T) {
	var input bytes.Buffer
	if err := png.Encode(&input, image.NewRGBA(image.Rect(0, 0, 1, 1))); err != nil {
		t.Fatal(err)
	}
	for _, size := range [][2]uint32{{1, 40_000_000}, {40_000_000, 1}} {
		header := append([]byte(nil), input.Bytes()[:33]...)
		binary.BigEndian.PutUint32(header[16:20], size[0])
		binary.BigEndian.PutUint32(header[20:24], size[1])
		binary.BigEndian.PutUint32(header[29:33], crc32.ChecksumIEEE(header[12:29]))
		if _, err := png.DecodeConfig(bytes.NewReader(header)); err != nil {
			t.Fatalf("invalid test header: %v", err)
		}
		_, _, _, err := scale.Thumbnail(bytes.NewReader(header))
		if err == nil || err.Error() != "image exceeds edge limit" {
			t.Fatalf("%dx%d header error = %v, want edge limit rejection before decode", size[0], size[1], err)
		}
	}
}
