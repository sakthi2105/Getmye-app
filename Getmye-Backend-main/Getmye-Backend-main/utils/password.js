const crypto = require('crypto');

const HASH_PREFIX = 'scrypt';
const SALT_BYTES = 16;
const KEY_LENGTH = 64;
const SCRYPT_PARAMS = { N: 16384, r: 8, p: 1 };

function isHashedPassword(value) {
  if (typeof value !== 'string') return false;
  const parts = value.split('$');
  return parts.length === 3 && parts[0] === HASH_PREFIX && parts[1].length > 0 && parts[2].length > 0;
}

function scryptAsync(password, saltHex) {
  return new Promise((resolve, reject) => {
    const salt = Buffer.from(saltHex, 'hex');
    crypto.scrypt(password, salt, KEY_LENGTH, SCRYPT_PARAMS, (err, derivedKey) => {
      if (err) return reject(err);
      resolve(derivedKey);
    });
  });
}

/**
 * Hashes a plain-text password with a random 16-byte salt using Node's built-in scrypt.
 * Format: `scrypt$<saltHex>$<hashHex>`
 * Idempotent: returns already-hashed values unchanged.
 */
async function hashPassword(plainPassword) {
  const clean = (plainPassword ?? '').toString().trim();
  if (!clean) return '';
  if (isHashedPassword(clean)) return clean;
  const saltHex = crypto.randomBytes(SALT_BYTES).toString('hex');
  const derivedKey = await scryptAsync(clean, saltHex);
  return `${HASH_PREFIX}$${saltHex}$${derivedKey.toString('hex')}`;
}

/**
 * Verifies a plain-text password against a stored value (hashed or legacy plain-text).
 * Uses constant-time comparison to prevent timing attacks.
 * Returns `{ match: boolean, needsRehash: boolean }`.
 */
async function verifyPassword(plainPassword, storedPassword) {
  const cleanInput = (plainPassword ?? '').toString().trim();
  const cleanStored = (storedPassword ?? '').toString().trim();
  if (!cleanStored) {
    return { match: false, needsRehash: false };
  }
  if (!cleanInput) {
    return { match: false, needsRehash: false };
  }

  if (isHashedPassword(cleanStored)) {
    try {
      const [, saltHex, hashHex] = cleanStored.split('$');
      const expected = Buffer.from(hashHex, 'hex');
      const actual = await scryptAsync(cleanInput, saltHex);
      if (expected.length !== actual.length) {
        return { match: false, needsRehash: false };
      }
      const match = crypto.timingSafeEqual(expected, actual);
      return { match, needsRehash: false };
    } catch (_) {
      return { match: false, needsRehash: false };
    }
  }

  // Legacy plain-text compatibility (constant-time compare + flag for transparent upgrade)
  const a = Buffer.from(cleanInput, 'utf8');
  const b = Buffer.from(cleanStored, 'utf8');
  const match = a.length === b.length && crypto.timingSafeEqual(a, b);
  return { match, needsRehash: match };
}

module.exports = {
  hashPassword,
  verifyPassword,
  isHashedPassword
};
