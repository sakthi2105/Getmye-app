const express = require('express');
const router = express.Router();
const LiveLocation = require('../models/LiveLocation');

const { emitTrackingUpdate } = require('../services/socketService');
const { buildPartnerIdVariants, buildPhoneVariants } = require('../utils/idVariants');

// POST /api/tracking/update - Partner sends live GPS coordinates
router.post('/update', async (req, res) => {
  try {
    const { partner_id, order_id, latitude, longitude, heading, speed, status } = req.body;
    if (!partner_id || latitude === undefined || longitude === undefined) {
      return res.status(400).json({ error: 'partner_id, latitude, and longitude are required' });
    }

    const partnerVariants = buildPartnerIdVariants(partner_id);
    const isOnlineVal = req.body.is_online !== undefined ? Boolean(req.body.is_online) : true;
    const prevLoc = await LiveLocation.findOne({ partner_id: { $in: partnerVariants } }).select('partner_id is_online status last_updated').lean();
    const canonicalPartnerKey = prevLoc ? prevLoc.partner_id : partner_id;
    const prevStaleMs = prevLoc && prevLoc.last_updated ? (Date.now() - new Date(prevLoc.last_updated).getTime()) : Infinity;
    const becameAvailableNow = isOnlineVal && status !== 'delivering' && (
      !prevLoc ||
      prevLoc.is_online === false ||
      prevLoc.status === 'delivering' ||
      prevStaleMs > 4.5 * 60 * 1000
    );

    const loc = await LiveLocation.findOneAndUpdate(
      { partner_id: canonicalPartnerKey },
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
    ).lean();

    // Broadcast live GPS to customer immediately BEFORE secondary DB sync/notifications
    emitTrackingUpdate(loc);
    res.json({ success: true, location: loc });

    // Run DeliveryPerson sync & waiting-customer checks asynchronously so GPS updates stay fast
    setImmediate(async () => {
      let partnerDpOnline = isOnlineVal;
      try {
        const DeliveryPerson = require('../models/DeliveryPerson');
        const existingDp = await DeliveryPerson.findOne({
          $or: [
            { DP_id: { $in: partnerVariants } },
            { mobile_number: { $in: buildPhoneVariants(partner_id) } }
          ]
        }).select('DP_id dp_status');

        if (existingDp) {
          if (req.body.is_online === false) {
            if (existingDp.dp_status !== 'offline') {
              existingDp.dp_status = 'offline';
              await existingDp.save();
            }
            partnerDpOnline = false;
          } else if (req.body.is_online === true) {
            if (existingDp.dp_status !== 'online') {
              existingDp.dp_status = 'online';
              await existingDp.save();
            }
            partnerDpOnline = true;
          } else {
            partnerDpOnline = /^online$/i.test(existingDp.dp_status || '');
            if (!partnerDpOnline) {
              await LiveLocation.updateOne({ partner_id: canonicalPartnerKey }, { is_online: false, status: 'offline' });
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
    });
  } catch (err) {
    console.error('Error updating live location:', err);
    res.status(500).json({ error: 'Failed to update live location' });
  }
});

// GET /api/tracking/:partner_id - Customer gets live location of partner
router.get('/:partner_id', async (req, res) => {
  try {
    const rawPid = req.params.partner_id;
    const loc = await LiveLocation.findOne({
      partner_id: { $in: buildPartnerIdVariants(rawPid) }
    }).sort({ last_updated: -1 }).lean();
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
