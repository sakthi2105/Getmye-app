const express = require('express');
const router = express.Router();
const OfferBanner = require('../models/OfferBanner');
const SlidingBanner = require('../models/SlidingBanner');
const WaitingBanner = require('../models/WaitingBanner');
const { getNextSequence } = require('../models/Counter');
const { convertToWebp } = require('../utils/imageConverter');
const { deleteFromS3 } = require('../utils/s3Storage');
const {
  DEFAULT_DAILY_OFFER_STOCK,
  getISTDayWindow,
  getActiveOfferBannerForToday
} = require('../services/offerService');
const { emitOfferStockUpdated } = require('../services/socketService');

// Default fallback offer if nothing has been uploaded yet
const DEFAULT_OFFER = {
  banner_id: 'DEFAULT-001',
  title: 'Special Dum Biriyani',
  badge: "TODAY'S SPECIAL",
  original_price: 120,
  offer_price: 65,
  stock_remaining: DEFAULT_DAILY_OFFER_STOCK,
  total_stock: DEFAULT_DAILY_OFFER_STOCK,
  daily_stock_limit: DEFAULT_DAILY_OFFER_STOCK,
  image_base64: null,
  image_url: 'assets/banner_biryani_65_4x5.jpg',
  is_active: true
};

// Default fallback sliding banners for regular homepage carousel
const DEFAULT_SLIDING_BANNERS = [
  {
    banner_id: 'DEFAULT-SLD-1',
    title: 'Chicken Biryani',
    item: 'Chicken Biryani',
    tag: 'CRUSHING OFFER',
    original_price: 150,
    offer_price: 49,
    budget: 49,
    image_url: null,
    image_base64: null,
    fallback_asset: 'assets/banner_biryani_crushing.jpg',
    order_index: 0,
    is_active: true
  },
  {
    banner_id: 'DEFAULT-SLD-2',
    title: 'Hot & Spicy Chicken Shawarma',
    item: 'Chicken Shawarma',
    tag: 'CRUSHING OFFER',
    original_price: 110,
    offer_price: 30,
    budget: 30,
    image_url: null,
    image_base64: null,
    fallback_asset: 'assets/banner_shawarma_crushing.jpg',
    order_index: 1,
    is_active: true
  },
  {
    banner_id: 'DEFAULT-SLD-3',
    title: 'Hot & Steamy Momos',
    item: 'Hot & Steamy Momos',
    tag: 'CRUSHING OFFER',
    original_price: 120,
    offer_price: 39,
    budget: 39,
    image_url: null,
    image_base64: null,
    fallback_asset: 'assets/banner_momos_crushing.jpg',
    order_index: 2,
    is_active: true
  }
];

// GET /api/banner/active - Retrieve current active offer banner for Customer Home
router.get('/active', async (req, res) => {
  try {
    const banner = await getActiveOfferBannerForToday();
    if (banner) {
      return res.json({ success: true, banner });
    }
    const { dateKey } = getISTDayWindow();
    return res.json({ success: true, banner: { ...DEFAULT_OFFER, stock_date: dateKey } });
  } catch (err) {
    console.error('Error fetching active banner:', err);
    res.status(500).json({ error: 'Failed to fetch active banner', banner: DEFAULT_OFFER });
  }
});

// GET /api/banner/all - Retrieve all uploaded banners for Admin history
router.get('/all', async (req, res) => {
  try {
    const banners = await OfferBanner.find().sort({ updated_at: -1 }).limit(30).lean();
    res.json({ success: true, count: banners.length, banners });
  } catch (err) {
    console.error('Error fetching all banners:', err);
    res.status(500).json({ error: 'Failed to fetch banners' });
  }
});

// POST /api/banner/upload - Admin uploads or updates offer banner
router.post('/upload', async (req, res) => {
  try {
    const {
      title,
      badge,
      original_price,
      offer_price,
      stock_remaining,
      total_stock,
      image_base64,
      image_url,
      is_active
    } = req.body;

    const bannerId = await getNextSequence('banner_id', 'BNR-', 4);
    const converted = await convertToWebp({
      image_base64,
      image_url,
      folder: 'banners/offer',
      filenamePrefix: bannerId
    });

    // If setting active, deactivate existing active banners
    const activeState = is_active !== false;
    if (activeState) {
      await OfferBanner.updateMany({}, { $set: { is_active: false } });
    }

    const { dateKey } = getISTDayWindow();
    const parsedStockRemaining =
      (stock_remaining != null && stock_remaining !== '' && !isNaN(Number(stock_remaining)))
        ? Math.max(0, Number(stock_remaining))
        : DEFAULT_DAILY_OFFER_STOCK;
    const parsedTotalStock =
      (total_stock != null && total_stock !== '' && !isNaN(Number(total_stock)))
        ? Math.max(0, Number(total_stock))
        : DEFAULT_DAILY_OFFER_STOCK;

    const newBanner = new OfferBanner({
      banner_id: bannerId,
      title: title || 'Special Dum Biriyani Deal',
      badge: badge || "HOT OFFER",
      original_price: (original_price != null && original_price !== '' && !isNaN(Number(original_price))) ? Number(original_price) : 120,
      offer_price: (offer_price != null && offer_price !== '' && !isNaN(Number(offer_price))) ? Number(offer_price) : 65,
      stock_remaining: parsedStockRemaining,
      total_stock: parsedTotalStock,
      daily_stock_limit: DEFAULT_DAILY_OFFER_STOCK,
      stock_date: dateKey,
      image_base64: converted.image_base64,
      image_url: converted.image_url,
      is_active: activeState
    });

    await newBanner.save();
    slidingImageCache.delete(bannerId);
    res.status(201).json({
      success: true,
      message: 'Offer banner uploaded and published successfully!',
      banner: newBanner
    });
  } catch (err) {
    console.error('Error uploading offer banner:', err);
    res.status(500).json({ error: 'Failed to save offer banner', details: err.message });
  }
});

// PUT /api/banner/stock - Quick update remaining stock count from Admin
router.put('/stock', async (req, res) => {
  try {
    const { stock_remaining, total_stock, banner_id } = req.body;
    if (stock_remaining == null && total_stock == null) {
      return res.status(400).json({ error: 'stock_remaining or total_stock is required' });
    }

    const { dateKey } = getISTDayWindow();
    const updateFields = { stock_date: dateKey };
    if (stock_remaining != null && !isNaN(Number(stock_remaining))) {
      updateFields.stock_remaining = Math.max(0, Number(stock_remaining));
    }
    if (total_stock != null && !isNaN(Number(total_stock))) {
      updateFields.total_stock = Math.max(0, Number(total_stock));
    }

    const filter = banner_id ? { banner_id } : { is_active: true };
    const banner = await OfferBanner.findOneAndUpdate(
      filter,
      { $set: updateFields },
      { returnDocument: 'after' }
    );

    if (banner) {
      emitOfferStockUpdated(banner);
    }

    res.json({ success: true, message: 'Stock updated', banner });
  } catch (err) {
    res.status(500).json({ error: err.message });
  }
});

// POST /api/banner/toggle/:id - Set a specific banner as active
router.post('/toggle/:id', async (req, res) => {
  try {
    const { id } = req.params;
    await OfferBanner.updateMany({}, { $set: { is_active: false } });
    const banner = await OfferBanner.findOneAndUpdate(
      { $or: [{ banner_id: id }, { _id: id }] },
      { $set: { is_active: true } },
      { returnDocument: 'after' }
    );
    res.json({ success: true, banner });
  } catch (err) {
    res.status(500).json({ error: err.message });
  }
});

// =========================================================================
// 🎠 SLIDING BANNERS (REGULAR USER CAROUSEL BANNERS)
// =========================================================================

// In-memory cache for sliding banner binary images so repeated requests are instant
const slidingImageCache = new Map();

// GET /api/banner/sliding/image/:id - Serve decoded binary image for a sliding banner
router.get('/sliding/image/:id', async (req, res) => {
  try {
    const cleanId = String(req.params.id || '').trim();
    if (!cleanId) return res.status(400).send('Invalid banner id');

    const cached = slidingImageCache.get(cleanId);
    if (cached) {
      res.set('Content-Type', cached.mime);
      res.set('Cache-Control', 'public, max-age=86400');
      return res.send(cached.buffer);
    }

    const filter = buildIdFilter(cleanId);
    const banner = await SlidingBanner.findOne(filter).select('banner_id image_base64 image_url').lean();
    if (banner && typeof banner.image_url === 'string' && banner.image_url.startsWith('http')) {
      return res.redirect(302, banner.image_url);
    }
    if (!banner || !banner.image_base64) {
      return res.status(404).send('Image not found');
    }

    const raw = banner.image_base64.trim();
    let mime = 'image/webp';
    let b64 = raw;
    if (raw.startsWith('data:')) {
      const commaIdx = raw.indexOf(',');
      if (commaIdx !== -1) {
        const header = raw.slice(5, commaIdx);
        const semiIdx = header.indexOf(';');
        if (semiIdx !== -1) mime = header.slice(0, semiIdx) || mime;
        b64 = raw.slice(commaIdx + 1);
      }
    }

    const buffer = Buffer.from(b64, 'base64');
    slidingImageCache.set(cleanId, { mime, buffer });
    if (banner.banner_id) slidingImageCache.set(banner.banner_id, { mime, buffer });

    res.set('Content-Type', mime);
    res.set('Cache-Control', 'public, max-age=86400');
    return res.send(buffer);
  } catch (err) {
    console.error('Error serving sliding banner image:', err);
    return res.status(500).send('Failed to load image');
  }
});

// GET /api/banner/sliding/active - Retrieve all active sliding banners for Regular Customer Home
router.get('/sliding/active', async (req, res) => {
  try {
    const banners = await SlidingBanner.find({ is_active: true })
      .select('-image_base64')
      .sort({ order_index: 1, updated_at: -1 })
      .lean();

    if (banners && banners.length > 0) {
      const baseOrigin = `${req.protocol}://${req.get('host')}`;
      const formatted = banners.map((b) => {
        if (!b.image_url && b.banner_id) {
          const ver = b.updated_at ? new Date(b.updated_at).getTime() : 1;
          return {
            ...b,
            image_url: `${baseOrigin}/api/banner/sliding/image/${encodeURIComponent(b.banner_id)}?v=${ver}`
          };
        }
        return b;
      });
      return res.json({ success: true, count: formatted.length, banners: formatted });
    }
    return res.json({ success: true, count: DEFAULT_SLIDING_BANNERS.length, banners: DEFAULT_SLIDING_BANNERS });
  } catch (err) {
    console.error('Error fetching active sliding banners:', err);
    res.status(500).json({ error: 'Failed to fetch sliding banners', banners: DEFAULT_SLIDING_BANNERS });
  }
});

// GET /api/banner/sliding/all - Retrieve all sliding banners for Admin list
router.get('/sliding/all', async (req, res) => {
  try {
    const banners = await SlidingBanner.find()
      .sort({ order_index: 1, updated_at: -1 })
      .lean();
    res.json({ success: true, count: banners.length, banners });
  } catch (err) {
    console.error('Error fetching all sliding banners:', err);
    res.status(500).json({ error: 'Failed to fetch sliding banners' });
  }
});

// POST /api/banner/sliding/upload - Admin uploads a new sliding banner
router.post('/sliding/upload', async (req, res) => {
  try {
    const {
      title,
      item,
      tag,
      original_price,
      offer_price,
      budget,
      image_base64,
      image_url,
      fallback_asset,
      order_index,
      is_active
    } = req.body;

    const bannerId = await getNextSequence('sliding_banner_id', 'SLD-', 3);
    const converted = await convertToWebp({
      image_base64,
      image_url,
      folder: 'banners/sliding',
      filenamePrefix: bannerId
    });

    const priceOffer = (offer_price != null && offer_price !== '' && !isNaN(Number(offer_price))) ? Number(offer_price) : 49;
    const priceBudget = (budget != null && budget !== '' && !isNaN(Number(budget))) ? Number(budget) : priceOffer;
    const priceOrig = (original_price != null && original_price !== '' && !isNaN(Number(original_price))) ? Number(original_price) : Math.round(priceOffer * 1.5);

    const newBanner = new SlidingBanner({
      banner_id: bannerId,
      title: title || item || 'Special Offer Deal',
      item: item || title || 'Chicken Biryani',
      tag: tag || 'CRUSHING OFFER',
      original_price: priceOrig,
      offer_price: priceOffer,
      budget: priceBudget,
      image_base64: converted.image_base64,
      image_url: converted.image_url,
      fallback_asset: fallback_asset || 'assets/banner_biryani_crushing.jpg',
      order_index: order_index != null ? Number(order_index) : 0,
      is_active: is_active !== false
    });

    await newBanner.save();
    slidingImageCache.delete(bannerId);
    res.status(201).json({
      success: true,
      message: 'Sliding banner created successfully!',
      banner: newBanner
    });
  } catch (err) {
    console.error('Error uploading sliding banner:', err);
    res.status(500).json({ error: 'Failed to save sliding banner', details: err.message });
  }
});

// Helper to safely query either banner_id or _id without Mongoose CastError
function buildIdFilter(id) {
  if (!id) return { _id: null };
  const cleanId = String(id).trim();
  const mongoose = require('mongoose');
  if (mongoose.isValidObjectId(cleanId)) {
    return { $or: [{ banner_id: cleanId }, { _id: cleanId }] };
  }
  return { banner_id: cleanId };
}

// PUT /api/banner/sliding/:id - Admin updates an existing sliding banner
router.put('/sliding/:id', async (req, res) => {
  try {
    const { id } = req.params;
    const filter = buildIdFilter(id);
    const updates = { ...req.body };
    delete updates._id;
    delete updates.banner_id;

    if (updates.offer_price != null) updates.offer_price = Number(updates.offer_price);
    if (updates.original_price != null) updates.original_price = Number(updates.original_price);
    if (updates.budget != null) updates.budget = Number(updates.budget);
    if (updates.order_index != null) updates.order_index = Number(updates.order_index);

    const existing = await SlidingBanner.findOne(filter).select('banner_id image_url').lean();
    if (!existing) {
      return res.status(404).json({ error: 'Sliding banner not found' });
    }

    if (updates.image_base64 !== undefined || updates.image_url !== undefined) {
      const converted = await convertToWebp({
        image_base64: updates.image_base64,
        image_url: updates.image_url,
        folder: 'banners/sliding',
        filenamePrefix: existing.banner_id || id
      });
      updates.image_base64 = converted.image_base64;
      updates.image_url = converted.image_url;
      if (existing.image_url && existing.image_url !== converted.image_url) {
        deleteFromS3(existing.image_url).catch(() => {});
      }
    }

    const updated = await SlidingBanner.findOneAndUpdate(
      filter,
      { $set: updates },
      { returnDocument: 'after' }
    );

    if (!updated) {
      return res.status(404).json({ error: 'Sliding banner not found' });
    }

    slidingImageCache.clear();
    res.json({ success: true, message: 'Sliding banner updated', banner: updated });
  } catch (err) {
    console.error('Error updating sliding banner:', err);
    res.status(500).json({ error: err.message });
  }
});

// DELETE /api/banner/sliding/:id - Admin deletes a sliding banner
router.delete('/sliding/:id', async (req, res) => {
  try {
    const { id } = req.params;
    const cleanId = String(id || '').trim();
    const filter = buildIdFilter(cleanId);
    let deleted = await SlidingBanner.findOneAndDelete(filter);
    if (deleted && deleted.image_url) {
      deleteFromS3(deleted.image_url).catch(() => {});
    }

    // If banner was a default preset in memory, ensure it is suppressed
    if (!deleted && cleanId.startsWith('DEFAULT-')) {
      const defaultMatch = DEFAULT_SLIDING_BANNERS.find(d => d.banner_id === cleanId);
      if (defaultMatch) {
        deleted = new SlidingBanner({
          ...defaultMatch,
          is_active: false
        });
        await deleted.save();
      }
    }

    slidingImageCache.clear();
    res.json({
      success: true,
      message: 'Sliding banner deleted successfully',
      banner: deleted || { banner_id: cleanId }
    });
  } catch (err) {
    console.error('Error deleting sliding banner:', err);
    res.status(500).json({ error: err.message });
  }
});

// POST /api/banner/sliding/toggle/:id - Toggle active status of a sliding banner
router.post('/sliding/toggle/:id', async (req, res) => {
  try {
    const { id } = req.params;
    const cleanId = String(id || '').trim();
    const filter = buildIdFilter(cleanId);
    let banner = await SlidingBanner.findOne(filter);

    // If it's a default banner not yet written to DB, initialize it with toggled state
    if (!banner && cleanId.startsWith('DEFAULT-')) {
      const defaultMatch = DEFAULT_SLIDING_BANNERS.find(d => d.banner_id === cleanId);
      if (defaultMatch) {
        banner = new SlidingBanner({
          ...defaultMatch,
          is_active: false
        });
        await banner.save();
        return res.json({
          success: true,
          message: `Banner is now inactive`,
          banner
        });
      }
    }

    if (!banner) {
      return res.status(404).json({ error: 'Sliding banner not found' });
    }

    banner.is_active = !banner.is_active;
    await banner.save();

    slidingImageCache.clear();
    res.json({ success: true, message: `Banner is now ${banner.is_active ? 'active' : 'inactive'}`, banner });
  } catch (err) {
    console.error('Error toggling sliding banner:', err);
    res.status(500).json({ error: err.message });
  }
});

// =========================================================================
// ⏳ WAITING PAGE BANNERS (DELIVERY PARTNER WAITING SCREEN CAROUSEL)
// =========================================================================

const waitingImageCache = new Map();

// GET /api/banner/waiting/image/:id - Serve decoded binary image for a waiting banner
router.get('/waiting/image/:id', async (req, res) => {
  try {
    const cleanId = String(req.params.id || '').trim();
    if (!cleanId) return res.status(400).send('Invalid banner id');

    const cached = waitingImageCache.get(cleanId);
    if (cached) {
      res.set('Content-Type', cached.mime);
      res.set('Cache-Control', 'public, max-age=86400');
      return res.send(cached.buffer);
    }

    const filter = buildIdFilter(cleanId);
    const banner = await WaitingBanner.findOne(filter).select('banner_id image_base64 image_url').lean();
    if (banner && typeof banner.image_url === 'string' && banner.image_url.startsWith('http')) {
      return res.redirect(302, banner.image_url);
    }
    if (!banner || !banner.image_base64) {
      return res.status(404).send('Image not found');
    }

    const raw = banner.image_base64.trim();
    let mime = 'image/webp';
    let b64 = raw;
    if (raw.startsWith('data:')) {
      const commaIdx = raw.indexOf(',');
      if (commaIdx !== -1) {
        const header = raw.slice(5, commaIdx);
        const semiIdx = header.indexOf(';');
        if (semiIdx !== -1) mime = header.slice(0, semiIdx) || mime;
        b64 = raw.slice(commaIdx + 1);
      }
    }

    const buffer = Buffer.from(b64, 'base64');
    waitingImageCache.set(cleanId, { mime, buffer });
    if (banner.banner_id) waitingImageCache.set(banner.banner_id, { mime, buffer });

    res.set('Content-Type', mime);
    res.set('Cache-Control', 'public, max-age=86400');
    return res.send(buffer);
  } catch (err) {
    console.error('Error serving waiting banner image:', err);
    return res.status(500).send('Failed to load image');
  }
});

// GET /api/banner/waiting/active - Retrieve all active waiting banners for Customer Waiting Screen
router.get('/waiting/active', async (req, res) => {
  try {
    const banners = await WaitingBanner.find({ is_active: true })
      .select('-image_base64')
      .sort({ order_index: 1, updated_at: -1 })
      .lean();

    const baseOrigin = `${req.protocol}://${req.get('host')}`;
    const formatted = (banners || []).map((b) => {
      if (!b.image_url && b.banner_id) {
        const ver = b.updated_at ? new Date(b.updated_at).getTime() : 1;
        return {
          ...b,
          image_url: `${baseOrigin}/api/banner/waiting/image/${encodeURIComponent(b.banner_id)}?v=${ver}`
        };
      }
      return b;
    });
    return res.json({ success: true, count: formatted.length, banners: formatted });
  } catch (err) {
    console.error('Error fetching active waiting banners:', err);
    res.status(500).json({ error: 'Failed to fetch waiting banners', banners: [] });
  }
});

// GET /api/banner/waiting/all - Retrieve all waiting banners for Admin list
router.get('/waiting/all', async (req, res) => {
  try {
    const banners = await WaitingBanner.find()
      .sort({ order_index: 1, updated_at: -1 })
      .lean();
    res.json({ success: true, count: banners.length, banners });
  } catch (err) {
    console.error('Error fetching all waiting banners:', err);
    res.status(500).json({ error: 'Failed to fetch waiting banners' });
  }
});

// POST /api/banner/waiting/upload - Admin uploads a new waiting banner
router.post('/waiting/upload', async (req, res) => {
  try {
    const {
      name,
      badge,
      rating,
      location,
      specialty,
      prep_time,
      image_base64,
      image_url,
      fallback_asset,
      order_index,
      is_active
    } = req.body;

    const bannerId = await getNextSequence('waiting_banner_id', 'WTG-', 3);
    const converted = await convertToWebp({
      image_base64,
      image_url,
      folder: 'banners/waiting',
      filenamePrefix: bannerId
    });

    const newBanner = new WaitingBanner({
      banner_id: bannerId,
      name: name || 'Partner Kitchen',
      badge: badge || 'ICONIC SPOT',
      rating: rating || '4.9',
      location: location || 'Kumbakonam',
      specialty: specialty || 'Freshly Prepared',
      prep_time: prep_time || '10-15m',
      image_base64: converted.image_base64,
      image_url: converted.image_url,
      fallback_asset: fallback_asset || 'assets/banner_biryani_crushing.jpg',
      order_index: order_index != null ? Number(order_index) : 0,
      is_active: is_active !== false
    });

    await newBanner.save();
    waitingImageCache.delete(bannerId);
    res.status(201).json({
      success: true,
      message: 'Waiting banner created successfully!',
      banner: newBanner
    });
  } catch (err) {
    console.error('Error uploading waiting banner:', err);
    res.status(500).json({ error: 'Failed to save waiting banner', details: err.message });
  }
});

// PUT /api/banner/waiting/:id - Admin updates an existing waiting banner
router.put('/waiting/:id', async (req, res) => {
  try {
    const filter = buildIdFilter(req.params.id);
    const updates = { ...req.body };
    delete updates._id;
    delete updates.banner_id;

    if (updates.order_index != null) updates.order_index = Number(updates.order_index);

    const existing = await WaitingBanner.findOne(filter).select('banner_id image_url').lean();
    if (!existing) {
      return res.status(404).json({ error: 'Waiting banner not found' });
    }

    if (updates.image_base64 !== undefined || updates.image_url !== undefined) {
      const converted = await convertToWebp({
        image_base64: updates.image_base64,
        image_url: updates.image_url,
        folder: 'banners/waiting',
        filenamePrefix: existing.banner_id || req.params.id
      });
      updates.image_base64 = converted.image_base64;
      updates.image_url = converted.image_url;
      if (existing.image_url && existing.image_url !== converted.image_url) {
        deleteFromS3(existing.image_url).catch(() => {});
      }
    }

    const updated = await WaitingBanner.findOneAndUpdate(
      filter,
      { $set: updates },
      { returnDocument: 'after' }
    );

    if (!updated) {
      return res.status(404).json({ error: 'Waiting banner not found' });
    }

    waitingImageCache.clear();
    res.json({ success: true, message: 'Waiting banner updated', banner: updated });
  } catch (err) {
    console.error('Error updating waiting banner:', err);
    res.status(500).json({ error: err.message });
  }
});

// DELETE /api/banner/waiting/:id - Admin deletes a waiting banner
router.delete('/waiting/:id', async (req, res) => {
  try {
    const cleanId = String(req.params.id || '').trim();
    const filter = buildIdFilter(cleanId);
    const deleted = await WaitingBanner.findOneAndDelete(filter);
    if (deleted && deleted.image_url) {
      deleteFromS3(deleted.image_url).catch(() => {});
    }

    waitingImageCache.clear();
    res.json({
      success: true,
      message: 'Waiting banner deleted successfully',
      banner: deleted || { banner_id: cleanId }
    });
  } catch (err) {
    console.error('Error deleting waiting banner:', err);
    res.status(500).json({ error: err.message });
  }
});

// POST /api/banner/waiting/toggle/:id - Toggle active status of a waiting banner
router.post('/waiting/toggle/:id', async (req, res) => {
  try {
    const cleanId = String(req.params.id || '').trim();
    const filter = buildIdFilter(cleanId);
    const banner = await WaitingBanner.findOne(filter);

    if (!banner) {
      return res.status(404).json({ error: 'Waiting banner not found' });
    }

    banner.is_active = !banner.is_active;
    await banner.save();

    waitingImageCache.clear();
    res.json({ success: true, message: `Banner is now ${banner.is_active ? 'active' : 'inactive'}`, banner });
  } catch (err) {
    console.error('Error toggling waiting banner:', err);
    res.status(500).json({ error: err.message });
  }
});

module.exports = router;


