const sharp = require('sharp');
const axios = require('axios');

/**
 * Converts any image (base64 data URI, raw base64, or HTTP/HTTPS image URL)
 * into a WebP data URI (`data:image/webp;base64,...`).
 *
 * Returns `{ image_base64, image_url }`:
 * - If conversion succeeds, `image_base64` is `data:image/webp;base64,...` and `image_url` is `null`
 *   so clients always render the converted WebP image.
 * - If `image_url` is a local asset path (e.g. `assets/...`), it is left untouched.
 * - If fetching an external `image_url` fails, the original `image_url` is preserved as fallback.
 */
async function convertToWebp({ image_base64, image_url, quality = 78, maxWidth = 1200, maxHeight = 800 } = {}) {
  let inputBuffer = null;

  if (image_base64 && typeof image_base64 === 'string' && image_base64.trim() !== '') {
    const trimmed = image_base64.trim();
    const base64Data = trimmed.includes(',') ? trimmed.split(',').slice(1).join(',') : trimmed;
    inputBuffer = Buffer.from(base64Data, 'base64');

    if (!inputBuffer.length) {
      throw new Error('Invalid base64 image data');
    }

    const webpBuffer = await sharp(inputBuffer)
      .rotate()
      .resize({ width: maxWidth, height: maxHeight, fit: 'inside', withoutEnlargement: true })
      .webp({ quality })
      .toBuffer();

    return {
      image_base64: `data:image/webp;base64,${webpBuffer.toString('base64')}`,
      image_url: null
    };
  }

  if (image_url && typeof image_url === 'string' && image_url.trim() !== '') {
    const trimmedUrl = image_url.trim();
    if (trimmedUrl.startsWith('http://') || trimmedUrl.startsWith('https://')) {
      try {
        const response = await axios.get(trimmedUrl, {
          responseType: 'arraybuffer',
          timeout: 10000
        });
        inputBuffer = Buffer.from(response.data);
        const webpBuffer = await sharp(inputBuffer)
          .rotate()
          .resize({ width: maxWidth, height: maxHeight, fit: 'inside', withoutEnlargement: true })
          .webp({ quality })
          .toBuffer();

        return {
          image_base64: `data:image/webp;base64,${webpBuffer.toString('base64')}`,
          image_url: null
        };
      } catch (err) {
        console.warn(`⚠️ Could not fetch/convert image_url (${trimmedUrl}) to WebP, keeping URL:`, err.message);
        return {
          image_base64: null,
          image_url: trimmedUrl
        };
      }
    }

    // Local asset path (e.g. assets/...)
    return {
      image_base64: null,
      image_url: trimmedUrl
    };
  }

  return {
    image_base64: null,
    image_url: null
  };
}

module.exports = { convertToWebp };
