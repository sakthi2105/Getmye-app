const express = require('express');
const router = express.Router();
const LiveLocation = require('../models/LiveLocation');

const { emitTrackingUpdate } = require('../services/socketService');

// POST /api/tracking/update - Partner sends live GPS coordinates
router.post('/update', async (req, res) => {
  try {
    const { partner_id, order_id, latitude, longitude, heading, speed, status } = req.body;
    if (!partner_id || latitude === undefined || longitude === undefined) {
      return res.status(400).json({ error: 'partner_id, latitude, and longitude are required' });
    }

    const isOnlineVal = req.body.is_online !== undefined ? Boolean(req.body.is_online) : true;
    const prevLoc = await LiveLocation.findOne({ partner_id }).select('is_online status last_updated').lean();
    const prevStaleMs = prevLoc && prevLoc.last_updated ? (Date.now() - new Date(prevLoc.last_updated).getTime()) : Infinity;
    const becameAvailableNow = isOnlineVal && status !== 'delivering' && (
      !prevLoc ||
      prevLoc.is_online === false ||
      prevLoc.status === 'delivering' ||
      prevStaleMs > 4.5 * 60 * 1000
    );

    const loc = await LiveLocation.findOneAndUpdate(
      { partner_id },
      {
        order_id: order_id || null,
        latitude: Number(latitude),
        longitude: Number(longitude),
        heading: Number(heading) || 0,
        speed: Number(speed) || 0,
        status: status || (isOnlineVal ? 'in_transit' : 'offline'),
        is_online: isOnlineVal,
        last_updated: new Date()
      },
      { upsert: true, returnDocument: 'after' }
    );

    // Sync DeliveryPerson model status with location online state ONLY when explicitly online or offline
    let partnerDpOnline = isOnlineVal;
    try {
      const DeliveryPerson = require('../models/DeliveryPerson');
      const numPart = partner_id.toString().trim().replace(/^dp_?/i, '');
      const dpIdRegex = new RegExp(`^(dp_?0*)?${numPart}$`, 'i');
      const existingDp = await DeliveryPerson.findOne({
        $or: [
          { DP_id: partner_id },
          { DP_id: new RegExp(`^${partner_id}$`, 'i') },
          { DP_id: dpIdRegex },
          { mobile_number: partner_id }
        ]
      }).select('DP_id dp_status');

      if (existingDp) {
        if (req.body.is_online === false) {
          existingDp.dp_status = 'offline';
          await existingDp.save();
          partnerDpOnline = false;
        } else if (req.body.is_online === true) {
          existingDp.dp_status = 'online';
          await existingDp.save();
          partnerDpOnline = true;
        } else {
          partnerDpOnline = /^online$/i.test(existingDp.dp_status || '');
          if (!partnerDpOnline) {
            await LiveLocation.updateOne({ partner_id }, { is_online: false, status: 'offline' });
          }
        }
      }
    } catch (_) {}

    if (partnerDpOnline && becameAvailableNow) {
      try {
        const { notifyWaitingCustomersThatPartnerIsAvailable } = require('../services/orderDispatchService');
        notifyWaitingCustomersThatPartnerIsAvailable({ partner_id }).catch(e => console.warn('Tracking online notification warn:', e.message));
      } catch (_) {}
    } else if (partnerDpOnline && isOnlineVal && status !== 'delivering') {
      try {
        const WaitingCustomer = require('../models/WaitingCustomer');
        const fourHoursAgo = new Date(Date.now() - 4 * 60 * 60 * 1000);
        const hasZeroOrBusyWait = await WaitingCustomer.exists({
          notified: false,
          reason: { $in: ['zero_online', 'all_busy'] },
          requested_at: { $gte: fourHoursAgo }
        });
        if (hasZeroOrBusyWait) {
          const { notifyWaitingCustomersThatPartnerIsAvailable } = require('../services/orderDispatchService');
          notifyWaitingCustomersThatPartnerIsAvailable({ partner_id }).catch(e => console.warn('Tracking waiting notification warn:', e.message));
        }
      } catch (_) {}
    }

    emitTrackingUpdate(loc);
    res.json({ success: true, location: loc });
  } catch (err) {
    console.error('Error updating live location:', err);
    res.status(500).json({ error: 'Failed to update live location' });
  }
});

// GET /api/tracking/:partner_id - Customer gets live location of partner
router.get('/:partner_id', async (req, res) => {
  try {
    const loc = await LiveLocation.findOne({ partner_id: req.params.partner_id });
    if (!loc) {
      // Default to Coimbatore center if not found
      return res.json({
        success: true,
        location: {
          partner_id: req.params.partner_id,
          latitude: 11.0168,
          longitude: 76.9558,
          status: 'in_transit',
          is_online: true
        }
      });
    }
    res.json({ success: true, location: loc });
  } catch (err) {
    console.error('Error fetching live location:', err);
    res.status(500).json({ error: 'Failed to fetch live location' });
  }
});

module.exports = router;
