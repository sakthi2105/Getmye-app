const express = require('express');
const router = express.Router();
const mongoose = require('mongoose');
const FoodSuggestion = require('../models/FoodSuggestion');
const Counter = require('../models/Counter');
const cache = require('../utils/cache');

const CACHE_TTL_MS = 5 * 60 * 1000;
const CACHE_PREFIX = 'foodSuggestions:';

const VALID_CATEGORIES = ['breakfast', 'lunch', 'snacks_dinner'];

async function getNextSequence(name, prefix = 'FOOD-', pad = 3) {
  try {
    const counter = await Counter.findByIdAndUpdate(
      name,
      { $inc: { seq: 1 } },
      { new: true, upsert: true }
    );
    const seqStr = String(counter.seq).padStart(pad, '0');
    return `${prefix}${seqStr}`;
  } catch (err) {
    const random = Math.floor(100 + Math.random() * 900);
    return `${prefix}${Date.now().toString().slice(-4)}${random}`;
  }
}

function buildFoodFilter(id) {
  if (!id) return { _id: null };
  const cleanId = String(id).trim();
  if (mongoose.isValidObjectId(cleanId)) {
    return { $or: [{ food_id: cleanId }, { _id: cleanId }] };
  }
  return { food_id: cleanId };
}

const DEFAULT_FOODS = [
  // Breakfast
  { name: 'Appam with Stew', icon: '🥞', category: 'breakfast', order_index: 0 },
  { name: 'Dosa (Plain / Roast)', icon: '🥞', category: 'breakfast', order_index: 1 },
  { name: 'Ghee Roast Dosa', icon: '🥞', category: 'breakfast', order_index: 2 },
  { name: 'Masala Dosa', icon: '🥞', category: 'breakfast', order_index: 3 },
  { name: 'Idli & Sambar', icon: '⚪', category: 'breakfast', order_index: 4 },
  { name: 'Idiyappam & Kurma', icon: '🍜', category: 'breakfast', order_index: 5 },
  { name: 'Medu Vada', icon: '🍩', category: 'breakfast', order_index: 6 },
  { name: 'Onion Uttapam', icon: '🥞', category: 'breakfast', order_index: 7 },
  { name: 'Pongal & Vada', icon: '🍲', category: 'breakfast', order_index: 8 },
  { name: 'Poori Masala', icon: '🫓', category: 'breakfast', order_index: 9 },
  { name: 'Rava Dosa', icon: '🥞', category: 'breakfast', order_index: 10 },
  { name: 'Filter Coffee', icon: '☕', category: 'breakfast', order_index: 11 },

  // Lunch
  { name: 'Biryani (Chicken)', icon: '🍗', category: 'lunch', order_index: 12 },
  { name: 'Biryani (Mutton)', icon: '🍖', category: 'lunch', order_index: 13 },
  { name: 'Biryani (Veg)', icon: '🍛', category: 'lunch', order_index: 14 },
  { name: 'Bisi Bele Bath', icon: '🍲', category: 'lunch', order_index: 15 },
  { name: 'Curd Rice', icon: '🍚', category: 'lunch', order_index: 16 },
  { name: 'Lemon Rice', icon: '🍋', category: 'lunch', order_index: 17 },
  { name: 'Sambar Rice', icon: '🍛', category: 'lunch', order_index: 18 },
  { name: 'Tomato Rice', icon: '🍅', category: 'lunch', order_index: 19 },
  { name: 'Veg Meals (Full)', icon: '🍱', category: 'lunch', order_index: 20 },
  { name: 'Chicken 65', icon: '🍗', category: 'lunch', order_index: 21 },

  // Snacks and Dinner
  { name: 'Bajji (Chilli / Vazhakkai)', icon: '🥟', category: 'snacks_dinner', order_index: 22 },
  { name: 'Bonda (Mysore / Aloo)', icon: '🧆', category: 'snacks_dinner', order_index: 23 },
  { name: 'Badam Milk', icon: '🥛', category: 'snacks_dinner', order_index: 24 },
  { name: 'Hot Momos', icon: '🥟', category: 'snacks_dinner', order_index: 25 },
  { name: 'Bun Parotta', icon: '🫓', category: 'snacks_dinner', order_index: 26 },
  { name: 'Butter Naan & Gravy', icon: '🫓', category: 'snacks_dinner', order_index: 27 },
  { name: 'Chicken Fried Rice', icon: '🍚', category: 'snacks_dinner', order_index: 28 },
  { name: 'Chicken Shawarma', icon: '🌯', category: 'snacks_dinner', order_index: 29 },
  { name: 'Chilli Parotta', icon: '🫓', category: 'snacks_dinner', order_index: 30 },
  { name: 'Egg Fried Rice', icon: '🍚', category: 'snacks_dinner', order_index: 31 },
  { name: 'Kothu Parotta', icon: '🥘', category: 'snacks_dinner', order_index: 32 },
  { name: 'Paneer Butter Masala', icon: '🍛', category: 'snacks_dinner', order_index: 33 },
  { name: 'Parotta & Salna', icon: '🫓', category: 'snacks_dinner', order_index: 34 },
];

async function ensureSeeded() {
  const totalCount = await FoodSuggestion.countDocuments();
  if (totalCount === 0) {
    for (const item of DEFAULT_FOODS) {
      const fid = await getNextSequence('food_suggestion_id', 'FOOD-', 3);
      await FoodSuggestion.create({ food_id: fid, ...item, is_active: true });
    }
  }
}

// GET /api/food-suggestions/active - Used by Customer App
router.get('/active', async (req, res) => {
  try {
    const category = (req.query.category || '').toString().trim().toLowerCase();
    const cacheKey = `${CACHE_PREFIX}active:${category || 'all'}`;
    const cached = cache.get(cacheKey);
    if (cached) {
      return res.json(cached);
    }

    await ensureSeeded();

    const query = { is_active: true };
    if (category && VALID_CATEGORIES.includes(category)) {
      query.category = category;
    }

    const foods = await FoodSuggestion.find(query)
      .sort({ order_index: 1, created_at: 1 })
      .lean();

    const payload = { success: true, count: foods.length, foods };
    cache.set(cacheKey, payload, CACHE_TTL_MS);
    res.json(payload);
  } catch (err) {
    console.error('Error fetching active food suggestions:', err);
    res.status(500).json({ error: 'Failed to fetch active food suggestions' });
  }
});

// GET /api/food-suggestions/all - Used by Admin Portal
router.get('/all', async (req, res) => {
  try {
    const category = (req.query.category || '').toString().trim().toLowerCase();
    const cacheKey = `${CACHE_PREFIX}all:${category || 'all'}`;
    const cached = cache.get(cacheKey);
    if (cached) {
      return res.json(cached);
    }

    await ensureSeeded();

    const query = {};
    if (category && VALID_CATEGORIES.includes(category)) {
      query.category = category;
    }

    const foods = await FoodSuggestion.find(query)
      .sort({ order_index: 1, created_at: 1 })
      .lean();

    const payload = { success: true, count: foods.length, foods };
    cache.set(cacheKey, payload, CACHE_TTL_MS);
    res.json(payload);
  } catch (err) {
    console.error('Error fetching all food suggestions:', err);
    res.status(500).json({ error: 'Failed to fetch food suggestions' });
  }
});

// POST /api/food-suggestions/add - Admin adds a new food item
router.post('/add', async (req, res) => {
  try {
    const { name, icon, category, order_index } = req.body;
    if (!name || !String(name).trim()) {
      return res.status(400).json({ error: 'Food name is required' });
    }
    const cleanCategory = (category || '').toString().trim().toLowerCase();
    if (!VALID_CATEGORIES.includes(cleanCategory)) {
      return res.status(400).json({
        error: 'Valid category is required (breakfast, lunch, snacks_dinner)'
      });
    }

    const foodId = await getNextSequence('food_suggestion_id', 'FOOD-', 3);
    const total = await FoodSuggestion.countDocuments();

    const food = await FoodSuggestion.create({
      food_id: foodId,
      name: String(name).trim(),
      icon: icon && String(icon).trim() ? String(icon).trim() : '🍽️',
      category: cleanCategory,
      order_index: typeof order_index === 'number' ? order_index : total,
      is_active: true
    });

    cache.clearPrefix(CACHE_PREFIX);
    res.status(201).json({ success: true, food });
  } catch (err) {
    console.error('Error adding food suggestion:', err);
    res.status(500).json({ error: 'Failed to add food suggestion' });
  }
});

// PUT /api/food-suggestions/:id - Admin edits food item
router.put('/:id', async (req, res) => {
  try {
    const { name, icon, category, is_active, order_index } = req.body;
    const food = await FoodSuggestion.findOne(buildFoodFilter(req.params.id));
    if (!food) {
      return res.status(404).json({ error: 'Food suggestion not found' });
    }

    if (name !== undefined && String(name).trim()) food.name = String(name).trim();
    if (icon !== undefined && String(icon).trim()) food.icon = String(icon).trim();
    if (category !== undefined) {
      const cleanCategory = String(category).trim().toLowerCase();
      if (!VALID_CATEGORIES.includes(cleanCategory)) {
        return res.status(400).json({
          error: 'Valid category is required (breakfast, lunch, snacks_dinner)'
        });
      }
      food.category = cleanCategory;
    }
    if (is_active !== undefined) food.is_active = Boolean(is_active);
    if (order_index !== undefined) food.order_index = Number(order_index);

    await food.save();
    cache.clearPrefix(CACHE_PREFIX);
    res.json({ success: true, food });
  } catch (err) {
    console.error('Error updating food suggestion:', err);
    res.status(500).json({ error: 'Failed to update food suggestion' });
  }
});

// PATCH /api/food-suggestions/toggle/:id - Admin toggles active/inactive
router.patch('/toggle/:id', async (req, res) => {
  try {
    const food = await FoodSuggestion.findOne(buildFoodFilter(req.params.id));
    if (!food) {
      return res.status(404).json({ error: 'Food suggestion not found' });
    }
    food.is_active = !food.is_active;
    await food.save();
    cache.clearPrefix(CACHE_PREFIX);
    res.json({ success: true, food });
  } catch (err) {
    console.error('Error toggling food suggestion:', err);
    res.status(500).json({ error: 'Failed to toggle food suggestion' });
  }
});

// DELETE /api/food-suggestions/:id - Admin deletes food item
router.delete('/:id', async (req, res) => {
  try {
    const deleted = await FoodSuggestion.findOneAndDelete(buildFoodFilter(req.params.id));
    if (!deleted) {
      return res.status(404).json({ error: 'Food suggestion not found' });
    }
    cache.clearPrefix(CACHE_PREFIX);
    res.json({ success: true, message: 'Food suggestion deleted' });
  } catch (err) {
    console.error('Error deleting food suggestion:', err);
    res.status(500).json({ error: 'Failed to delete food suggestion' });
  }
});

module.exports = router;
