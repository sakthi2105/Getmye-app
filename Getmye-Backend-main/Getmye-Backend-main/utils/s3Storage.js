const crypto = require('crypto');
const axios = require('axios');
const sharp = require('sharp');
const { S3Client, PutObjectCommand, DeleteObjectCommand, GetObjectCommand } = require('@aws-sdk/client-s3');
const { getSignedUrl } = require('@aws-sdk/s3-request-presigner');

let cachedClient = null;
let cachedConfigKey = null;

function getS3Config() {
  const region = (process.env.AWS_REGION || 'ap-southeast-2').trim();
  const bucket = (process.env.AWS_S3_BUCKET_NAME || 'getmye-uploads').trim();
  const accessKeyId = (process.env.AWS_ACCESS_KEY_ID || '').trim();
  const secretAccessKey = (process.env.AWS_SECRET_ACCESS_KEY || '').trim();
  const cloudfrontUrl = (process.env.AWS_CLOUDFRONT_URL || '').trim().replace(/\/+$/, '');
  const signKyc = (process.env.AWS_S3_SIGN_KYC || 'true').trim().toLowerCase() !== 'false';

  return { region, bucket, accessKeyId, secretAccessKey, cloudfrontUrl, signKyc };
}

function isPlaceholder(val) {
  if (!val) return true;
  const lower = val.toLowerCase();
  return lower.startsWith('your_') || lower.startsWith('<your') || lower === 'changeme';
}

function isS3Configured() {
  const { bucket, accessKeyId, secretAccessKey } = getS3Config();
  return !isPlaceholder(bucket) && !isPlaceholder(accessKeyId) && !isPlaceholder(secretAccessKey);
}

function getS3Client() {
  const { region, accessKeyId, secretAccessKey } = getS3Config();
  if (!isS3Configured()) {
    throw new Error(
      'AWS S3 credentials are not configured. Set AWS_REGION, AWS_S3_BUCKET_NAME, AWS_ACCESS_KEY_ID, and AWS_SECRET_ACCESS_KEY in .env'
    );
  }
  const configKey = `${region}:${accessKeyId}`;
  if (!cachedClient || cachedConfigKey !== configKey) {
    cachedClient = new S3Client({
      region,
      credentials: { accessKeyId, secretAccessKey }
    });
    cachedConfigKey = configKey;
  }
  return cachedClient;
}

function buildPublicS3Url(key) {
  const { region, bucket, cloudfrontUrl } = getS3Config();
  const cleanKey = String(key || '').replace(/^\/+/, '');
  if (cloudfrontUrl) {
    return `${cloudfrontUrl}/${cleanKey}`;
  }
  return `https://${bucket}.s3.${region}.amazonaws.com/${cleanKey}`;
}

function extractS3KeyFromUrl(urlOrKey) {
  if (!urlOrKey || typeof urlOrKey !== 'string') return null;
  const trimmed = urlOrKey.trim();
  if (!trimmed || trimmed.startsWith('data:') || trimmed.startsWith('assets/')) return null;

  const { bucket, cloudfrontUrl } = getS3Config();

  if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
    return trimmed.replace(/^\/+/, '');
  }

  try {
    const parsed = new URL(trimmed);
    const host = parsed.hostname.toLowerCase();
    const pathname = decodeURIComponent(parsed.pathname).replace(/^\/+/, '');

    if (cloudfrontUrl) {
      const cfHost = new URL(cloudfrontUrl).hostname.toLowerCase();
      if (host === cfHost) return pathname;
    }

    if (bucket && host.startsWith(`${bucket.toLowerCase()}.s3`)) {
      return pathname;
    }

    if (bucket && host.startsWith('s3.') && pathname.startsWith(`${bucket}/`)) {
      return pathname.slice(bucket.length + 1);
    }

    return null;
  } catch (_) {
    return null;
  }
}

async function optimizeBufferToWebp(inputBuffer, { quality = 80, maxWidth = 1200, maxHeight = 1200 } = {}) {
  try {
    const webpBuffer = await sharp(inputBuffer)
      .rotate()
      .resize({ width: maxWidth, height: maxHeight, fit: 'inside', withoutEnlargement: true })
      .webp({ quality })
      .toBuffer();
    return { buffer: webpBuffer, contentType: 'image/webp', ext: 'webp' };
  } catch (err) {
    console.warn('⚠️ Sharp WebP conversion skipped, uploading original buffer:', err.message);
    return { buffer: inputBuffer, contentType: 'image/jpeg', ext: 'jpg' };
  }
}

function sanitizeSegment(str, fallback = 'file') {
  const cleaned = String(str || fallback)
    .trim()
    .replace(/[^a-zA-Z0-9._-]/g, '_')
    .replace(/_+/g, '_')
    .replace(/^_+|_+$/g, '');
  return cleaned || fallback;
}

async function uploadBufferToS3(
  inputBuffer,
  {
    folder = 'uploads',
    filenamePrefix = 'img',
    convertToWebp = true,
    quality = 80,
    maxWidth = 1200,
    maxHeight = 1200,
    isPrivate = false
  } = {}
) {
  if (!inputBuffer || !Buffer.isBuffer(inputBuffer) || inputBuffer.length === 0) {
    throw new Error('Empty image buffer cannot be uploaded to S3');
  }

  const client = getS3Client();
  const { bucket } = getS3Config();

  const processed = convertToWebp
    ? await optimizeBufferToWebp(inputBuffer, { quality, maxWidth, maxHeight })
    : { buffer: inputBuffer, contentType: 'image/jpeg', ext: 'jpg' };

  const cleanFolder = String(folder || 'uploads').replace(/^\/+|\/+$/g, '');
  const cleanPrefix = sanitizeSegment(filenamePrefix, 'img');
  const uniqueSuffix = `${Date.now()}-${crypto.randomBytes(4).toString('hex')}`;
  const key = `${cleanFolder}/${cleanPrefix}-${uniqueSuffix}.${processed.ext}`;

  await client.send(
    new PutObjectCommand({
      Bucket: bucket,
      Key: key,
      Body: processed.buffer,
      ContentType: processed.contentType,
      CacheControl: isPrivate ? 'private, max-age=3600' : 'public, max-age=31536000'
    })
  );

  return {
    key,
    url: buildPublicS3Url(key),
    contentType: processed.contentType,
    size: processed.buffer.length
  };
}

function parseBase64ToBuffer(raw) {
  if (!raw || typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const base64Data = trimmed.includes(',') ? trimmed.split(',').slice(1).join(',') : trimmed;
  const buf = Buffer.from(base64Data, 'base64');
  return buf.length > 0 ? buf : null;
}

/**
 * Accepts a Buffer, base64 string / data URI, S3 URL, external HTTP URL, or local asset path.
 * Uploads binary/base64 (and optionally external URLs) to AWS S3 and returns `{ url, key }`.
 */
async function uploadImageToS3(input, options = {}) {
  if (!input) return { url: null, key: null };

  if (Buffer.isBuffer(input)) {
    return await uploadBufferToS3(input, options);
  }

  if (typeof input === 'string') {
    const trimmed = input.trim();
    if (!trimmed) return { url: null, key: null };

    // Keep Flutter bundled asset paths untouched
    if (trimmed.startsWith('assets/')) {
      return { url: trimmed, key: null };
    }

    // Already hosted in our S3 bucket
    const existingS3Key = extractS3KeyFromUrl(trimmed);
    if (existingS3Key) {
      return { url: buildPublicS3Url(existingS3Key), key: existingS3Key };
    }

    // External URL (e.g. Unsplash preset or pasted image URL)
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      if (options.fetchExternal !== false) {
        try {
          const resp = await axios.get(trimmed, { responseType: 'arraybuffer', timeout: 10000 });
          const buf = Buffer.from(resp.data);
          if (buf.length > 0) {
            return await uploadBufferToS3(buf, options);
          }
        } catch (err) {
          console.warn(`⚠️ Could not mirror external URL to S3 (${trimmed}):`, err.message);
        }
      }
      return { url: trimmed, key: null };
    }

    // Data URI or raw Base64
    const buf = parseBase64ToBuffer(trimmed);
    if (buf) {
      return await uploadBufferToS3(buf, options);
    }
  }

  return { url: null, key: null };
}

async function getSignedS3Url(urlOrKey, expiresInSeconds = 3600) {
  if (!urlOrKey || typeof urlOrKey !== 'string') return urlOrKey || null;
  const trimmed = urlOrKey.trim();
  if (!trimmed) return null;

  const { signKyc, bucket } = getS3Config();
  if (!signKyc || !isS3Configured()) return trimmed;

  const key = extractS3KeyFromUrl(trimmed);
  if (!key) return trimmed;

  try {
    const client = getS3Client();
    return await getSignedUrl(
      client,
      new GetObjectCommand({ Bucket: bucket, Key: key }),
      { expiresIn: expiresInSeconds }
    );
  } catch (err) {
    console.warn('⚠️ Failed to sign S3 URL, returning stored URL:', err.message);
    return trimmed;
  }
}

async function deleteFromS3(urlOrKey) {
  const key = extractS3KeyFromUrl(urlOrKey);
  if (!key || !isS3Configured()) return false;
  try {
    const client = getS3Client();
    const { bucket } = getS3Config();
    await client.send(new DeleteObjectCommand({ Bucket: bucket, Key: key }));
    return true;
  } catch (err) {
    console.warn(`⚠️ Failed to delete S3 object (${key}):`, err.message);
    return false;
  }
}

/**
 * Resolves a stored DB image field (new S3 URL string or legacy Buffer) into a URL/data URI string.
 */
function resolveStoredImageValue(val, { rawBase64Fallback = false } = {}) {
  if (!val) return null;
  if (typeof val === 'string') {
    const trimmed = val.trim();
    return trimmed || null;
  }
  let buf = null;
  if (Buffer.isBuffer(val)) {
    buf = val;
  } else if (val.buffer && Buffer.isBuffer(val.buffer)) {
    buf = val.buffer;
  } else {
    try {
      buf = Buffer.from(val);
    } catch (_) {
      buf = null;
    }
  }
  if (!buf || buf.length === 0) return null;
  const b64 = buf.toString('base64');
  return rawBase64Fallback ? b64 : `data:image/jpeg;base64,${b64}`;
}

module.exports = {
  getS3Config,
  isS3Configured,
  buildPublicS3Url,
  extractS3KeyFromUrl,
  uploadBufferToS3,
  uploadImageToS3,
  getSignedS3Url,
  deleteFromS3,
  resolveStoredImageValue
};

