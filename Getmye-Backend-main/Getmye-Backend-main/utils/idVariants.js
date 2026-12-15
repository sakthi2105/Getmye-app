/**
 * Builds exact string variants for indexed MongoDB `$in` queries,
 * avoiding case-insensitive RegExp scans that bypass B-tree indexes.
 */

function buildOrderIdVariants(rawOrderId) {
  const clean = (rawOrderId || '').toString().trim();
  if (!clean) return [];
  const variants = new Set([clean, clean.toUpperCase(), clean.toLowerCase()]);
  return Array.from(variants);
}

function buildPartnerIdVariants(rawPartnerId) {
  const clean = (rawPartnerId || '').toString().trim();
  if (!clean) return [];

  const variants = new Set([clean, clean.toLowerCase(), clean.toUpperCase()]);
  const digits = clean.replace(/[^0-9]/g, '');
  const looksLikeDpId = /^dp/i.test(clean) || (digits.length > 0 && digits.length <= 5);

  if (digits.length > 0 && looksLikeDpId) {
    const stripped = digits.replace(/^0+/, '');
    const numClean = stripped.length > 0 ? stripped : '0';

    variants.add(numClean);
    variants.add(`dp_${numClean}`);
    variants.add(`DP_${numClean}`);
    variants.add(`dp${numClean}`);
    variants.add(`DP${numClean}`);

    for (const padLen of [2, 3, 4]) {
      const padded = numClean.padStart(padLen, '0');
      variants.add(`dp_${padded}`);
      variants.add(`DP_${padded}`);
      variants.add(`dp${padded}`);
      variants.add(`DP${padded}`);
    }
  } else if (digits.length >= 10) {
    const ten = digits.slice(-10);
    variants.add(digits);
    variants.add(ten);
    variants.add(`+91${ten}`);
    variants.add(`+91 ${ten}`);
    variants.add(`91${ten}`);
    variants.add(`0${ten}`);
  }

  return Array.from(variants);
}

function buildPhoneVariants(rawPhone) {
  const clean = (rawPhone || '').toString().trim();
  if (!clean) return [];

  const variants = new Set([clean]);
  const digits = clean.replace(/\D/g, '');
  if (digits) {
    variants.add(digits);
    if (digits.length >= 10) {
      const ten = digits.slice(-10);
      variants.add(ten);
      variants.add(`+91${ten}`);
      variants.add(`+91 ${ten}`);
      variants.add(`91${ten}`);
      variants.add(`0${ten}`);
    }
  }

  return Array.from(variants);
}

module.exports = {
  buildOrderIdVariants,
  buildPartnerIdVariants,
  buildPhoneVariants
};
