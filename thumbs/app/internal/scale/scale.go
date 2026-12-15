package scale

import (
	"bytes"
	"errors"
	"image"
	_ "image/jpeg"
	"image/png"
	"io"

	"golang.org/x/image/draw"
)

const LongEdge = 256
const MaxPixels = 40_000_000
const MaxEdge = 16384

func Thumbnail(src io.Reader) ([]byte, int, int, error) {
	var header bytes.Buffer
	config, format, err := image.DecodeConfig(io.TeeReader(src, &header))
	if err != nil || (format != "png" && format != "jpeg") {
		return nil, 0, 0, errors.New("not an image")
	}
	if config.Width <= 0 || config.Height <= 0 || int64(config.Width)*int64(config.Height) > MaxPixels {
		return nil, 0, 0, errors.New("image exceeds pixel limit")
	}
	if config.Width > MaxEdge || config.Height > MaxEdge {
		return nil, 0, 0, errors.New("image exceeds edge limit")
	}
	// DecodeConfig consumes the header; replay it before the remaining stream.
	img, _, err := image.Decode(io.MultiReader(&header, src))
	if err != nil {
		return nil, 0, 0, errors.New("not an image")
	}
	w, h := config.Width, config.Height
	if w > LongEdge || h > LongEdge {
		if w >= h {
			h = max(1, h*LongEdge/w)
			w = LongEdge
		} else {
			w = max(1, w*LongEdge/h)
			h = LongEdge
		}
		dst := image.NewRGBA(image.Rect(0, 0, w, h))
		draw.CatmullRom.Scale(dst, dst.Bounds(), img, img.Bounds(), draw.Src, nil)
		img = dst
	}
	var out bytes.Buffer
	if err := png.Encode(&out, img); err != nil {
		return nil, 0, 0, err
	}
	return out.Bytes(), w, h, nil
}
