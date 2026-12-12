const express = require('express');
const router = express.Router();
const multer = require('multer');
const Profile = require('../models/Profile');
const { uploadImageToS3, deleteFromS3, resolveStoredImageValue } = require('../utils/s3Storage');

const upload = multer({ storage: multer.memoryStorage() });

// PUT /api/editp/update
router.put('/update', upload.single('profile_picture'), async (req, res) => {
  try {
    const { name, mobile_number, email, profile_picture_base64 } = req.body;
    const profilePictureInput = req.file ? req.file.buffer : (profile_picture_base64 || null);

    if (!mobile_number) {
      return res.status(400).json({ message: 'mobile_number is required' });
    }

    const cleanMobile = mobile_number.toString().trim();
    const existing = await Profile.findOne({ mobile_number: cleanMobile }).lean();
    if (!existing) {
      return res.status(404).json({ message: 'User not found' });
    }

    const updateFields = {};
    if (name !== undefined) updateFields.name = name;
    if (email !== undefined) updateFields.email = email.toString().trim().toLowerCase();

    if (profilePictureInput) {
      const uploaded = await uploadImageToS3(profilePictureInput, {
        folder: 'profiles/customers',
        filenamePrefix: existing.user_id || cleanMobile,
        maxWidth: 600,
        maxHeight: 600,
        quality: 82
      });
      if (uploaded.url) {
        updateFields.profile_picture = uploaded.url;
        if (typeof existing.profile_picture === 'string' && existing.profile_picture !== uploaded.url) {
          deleteFromS3(existing.profile_picture).catch(() => {});
        }
      }
    }

    const updated = await Profile.findOneAndUpdate(
      { mobile_number: cleanMobile },
      { $set: updateFields },
      { returnDocument: 'after' }
    ).lean();

    const resolvedUrl = resolveStoredImageValue(updated?.profile_picture);

    res.json({
      message: '✅ Profile updated successfully',
      profile_picture: resolvedUrl,
      profile_picture_url: resolvedUrl
    });
  } catch (err) {
    console.error('❌ Update error:', err);
    res.status(500).json({ message: 'Server error', error: err.message });
  }
});

module.exports = router;
