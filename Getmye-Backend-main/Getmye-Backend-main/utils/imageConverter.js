const { uploadImageToS3 } = require('./s3Storage');

/**
 * Converts any image (base64 data URI, raw base64, or HTTP/HTTPS image URL)
 * to optimized WebP, uploads it to AWS S3, and returns `{ image_base64: null, image_url }`.
 *
 * - Local asset paths (`assets/...`) are preserved in `image_url` untouched.
 * - If S3 upload succeeds, `image_url` is the S3 URL and `image_base64` is `null`
 *   so only the path URL is stored in MongoDB.
 */
async function convertToWebp({
  image_base64,
  image_url,
  folder = 'banners',
  filenamePrefix = 'banner',
  quality = 80,
  maxWidth = 1200,
  maxHeight = 800
} = {}) {
  const source =
    (image_base64 && typeof image_base64 === 'string' && image_base64.trim() !== '')
      ? image_base64.trim()
      : (image_url && typeof image_url === 'string' && image_url.trim() !== '')
        ? image_url.trim()
        : null;

  if (!source) {
    return { image_base64: null, image_url: null };
  }

  const uploaded = await uploadImageToS3(source, {
    folder,
    filenamePrefix,
    quality,
    maxWidth,
    maxHeight,
    fetchExternal: true
  });

  return {
    image_base64: null,
    image_url: uploaded.url
  };
}

module.exports = { convertToWebp };
