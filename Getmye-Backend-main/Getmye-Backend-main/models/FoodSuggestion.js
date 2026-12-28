const mongoose = require('mongoose');

const FoodSuggestionSchema = new mongoose.Schema({
  food_id: {
    type: String,
    required: true,
    unique: true,
    index: true
  },
  name: {
    type: String,
    required: true,
    trim: true
  },
  icon: {
    type: String,
    default: '🍽️',
    trim: true
  },
  category: {
    type: String,
    enum: ['breakfast', 'lunch', 'snacks_dinner'],
    required: true,
    index: true
  },
  order_index: {
    type: Number,
    default: 0
  },
  is_active: {
    type: Boolean,
    default: true
  }
}, {
  collection: 'food_suggestions',
  timestamps: { createdAt: 'created_at', updatedAt: 'updated_at' }
});

module.exports = mongoose.model('FoodSuggestion', FoodSuggestionSchema);
