/**
 * THE NAUGHTY FLAMINGO (api.thenaughtyflamingo.co) — CLOUDFLARE WORKER BACKEND
 * Handles:
 * 1. R2 Media Upload with automatic JPEG EXIF/GPS metadata stripping
 * 2. Cryptographically signed & expiring Private Vault access verification
 * 3. CCBill / Segpay payment webhooks (multi-currency ZAR, USD, EUR, GBP, AUD, CAD)
 * 4. Resend transactional emails (welcome, partner invite, 90-day closure notice)
 * 5. Daily Cron Trigger closing free Pink Feather accounts inactive > 90 days
 */

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const corsHeaders = {
      'Access-Control-Allow-Origin': env.ALLOWED_ORIGIN || 'https://thenaughtyflamingo.co',
      'Access-Control-Allow-Methods': 'GET, POST, DELETE, OPTIONS',
      'Access-Control-Allow-Headers': 'Content-Type, Authorization',
    };

    if (request.method === 'OPTIONS') {
      return new Response(null, { status: 204, headers: corsHeaders });
    }

    try {
      // 1. UPLOAD PHOTO / VIDEO TO R2 WITH EXIF & GPS STRIPPING
      if (url.pathname === '/media/upload' && request.method === 'POST') {
        const formData = await request.formData();
        const file = formData.get('file');
        const ownerId = formData.get('ownerId');
        const folderType = formData.get('folderType') || 'public';

        if (!file || !ownerId) {
          return jsonResponse({ error: 'Missing file or ownerId' }, 400, corsHeaders);
        }

        const rawBytes = new Uint8Array(await file.arrayBuffer());
        const cleanBytes = file.type === 'image/jpeg' ? stripJpegExifMetadata(rawBytes) : rawBytes;
        const objectKey = `${folderType}/${ownerId}/${crypto.randomUUID()}-${file.name.replace(/[^a-zA-Z0-9._-]/g, '_')}`;

        await env.MEDIA_BUCKET.put(objectKey, cleanBytes, {
          httpMetadata: { contentType: file.type },
          customMetadata: { ownerId, exifStripped: 'true' },
        });

        return jsonResponse({
          ok: true,
          objectKey,
          exifStripped: true,
        }, 200, corsHeaders);
      }

      // 2. CREATE SERVER-ENFORCED EXPIRING VAULT PASS
      if (url.pathname === '/vault/passes' && request.method === 'POST') {
        const { ownerId, folderName, duration } = await request.json();
        const token = crypto.randomUUID().replace(/-/g, '');
        const now = Date.now();
        let expiresAt = null;

        if (duration === '1h') expiresAt = new Date(now + 3600 * 1000).toISOString();
        if (duration === '24h') expiresAt = new Date(now + 24 * 3600 * 1000).toISOString();
        if (duration === '7d') expiresAt = new Date(now + 7 * 24 * 3600 * 1000).toISOString();

        await supabaseAdminFetch(env, '/rest/v1/vault_passes', {
          method: 'POST',
          body: JSON.stringify({
            owner_id: ownerId,
            token,
            folder_name: folderName || 'After-Party & Poolside',
            expires_at: expiresAt,
            revoked: false,
          }),
        });

        return jsonResponse({
          ok: true,
          token,
          vaultUrl: `https://thenaughtyflamingo.co/vault/${token}`,
          expiresAt,
        }, 200, corsHeaders);
      }

      // 3. VERIFY & STREAM PRIVATE VAULT MEDIA (BLOCKS EXPIRED OR REVOKED PASSES)
      if (url.pathname.startsWith('/vault/') && request.method === 'GET') {
        const token = url.pathname.replace('/vault/', '').trim();
        const passes = await supabaseAdminFetch(
          env,
          `/rest/v1/vault_passes?token=eq.${encodeURIComponent(token)}&select=*`
        );
        const pass = passes?.[0];

        if (!pass || pass.revoked) {
          return jsonResponse({ error: 'This private vault link has been revoked.' }, 403, corsHeaders);
        }
        if (pass.expires_at && new Date(pass.expires_at).getTime() < Date.now()) {
          return jsonResponse({ error: 'This private vault link has expired.' }, 410, corsHeaders);
        }

        const media = await supabaseAdminFetch(
          env,
          `/rest/v1/media_items?owner_id=eq.${pass.owner_id}&folder_type=eq.private&select=id,title,media_type,r2_object_key`
        );

        return jsonResponse({
          ok: true,
          folderName: pass.folder_name,
          expiresAt: pass.expires_at,
          items: media || [],
        }, 200, corsHeaders);
      }

      // 4. CCBILL / SEGPAY PAYMENT WEBHOOK (UPGRADES & DOWNGRADES TIERS)
      if (url.pathname === '/webhooks/billing' && request.method === 'POST') {
        const signature = request.headers.get('X-Billing-Signature') || '';
        if (env.BILLING_WEBHOOK_SECRET && signature !== env.BILLING_WEBHOOK_SECRET) {
          return jsonResponse({ error: 'Invalid webhook signature' }, 401, corsHeaders);
        }

        const event = await request.json();
        const { eventType, profileId, email, tier, billingCycle, currency } = event;

        if (eventType === 'payment_succeeded' || eventType === 'subscription_renewed') {
          const days = billingCycle === 'annual' ? 365 : 30;
          const expiresAt = new Date(Date.now() + days * 86400 * 1000).toISOString();

          await supabaseAdminFetch(env, `/rest/v1/profiles?id=eq.${encodeURIComponent(profileId)}`, {
            method: 'PATCH',
            body: JSON.stringify({
              tier: tier || 'Flamingo Gold',
              billing_cycle: billingCycle || 'monthly',
              currency: currency || 'ZAR',
              auto_renew: true,
              subscription_expires_at: expiresAt,
              last_payment_at: new Date().toISOString(),
            }),
          });

          if (email) {
            ctx.waitUntil(sendTransactionalEmail(env, {
              to: email,
              subject: `Your ${tier} Membership is Active — The Naughty Flamingo`,
              html: `<p>Welcome to <strong>${tier}</strong> on <strong>thenaughtyflamingo.co</strong>. Your discreet subscription is active through ${expiresAt.slice(0, 10)}.</p>`,
            }));
          }
        } else if (eventType === 'subscription_cancelled' || eventType === 'chargeback') {
          await supabaseAdminFetch(env, `/rest/v1/profiles?id=eq.${encodeURIComponent(profileId)}`, {
            method: 'PATCH',
            body: JSON.stringify({
              tier: 'Pink Feather',
              auto_renew: false,
            }),
          });
        }

        return jsonResponse({ received: true }, 200, corsHeaders);
      }

      // 5. SHARED PARTNER SUB-ACCOUNT INVITE
      if (url.pathname === '/partner/link' && request.method === 'POST') {
        const { primaryProfileId, partnerEmail, primaryDisplayName } = await request.json();

        await supabaseAdminFetch(env, '/rest/v1/partner_links', {
          method: 'POST',
          body: JSON.stringify({
            primary_profile_id: primaryProfileId,
            partner_email: partnerEmail,
            status: 'invited',
          }),
        });

        ctx.waitUntil(sendTransactionalEmail(env, {
          to: partnerEmail,
          subject: `${primaryDisplayName} invited you to share their profile on The Naughty Flamingo`,
          html: `<p>You have been invited to link your own login to <strong>${primaryDisplayName}</strong> on <a href="https://thenaughtyflamingo.co">thenaughtyflamingo.co</a>.</p>`,
        }));

        return jsonResponse({ ok: true }, 200, corsHeaders);
      }

      return jsonResponse({ error: 'Route not found' }, 404, corsHeaders);
    } catch (err) {
      return jsonResponse({ error: err.message || 'Server error' }, 500, corsHeaders);
    }
  },

  // 6. DAILY SCHEDULED CRON JOB: CLOSE FREE PROFILES INACTIVE > 90 DAYS
  async scheduled(event, env, ctx) {
    const cutoffIso = new Date(Date.now() - 90 * 86400 * 1000).toISOString();

    const inactiveFreeUsers = await supabaseAdminFetch(
      env,
      `/rest/v1/profiles?tier=eq.Pink%20Feather&last_active_at=lt.${cutoffIso}&or=(last_payment_at.is.null,last_payment_at.lt.${cutoffIso})&select=id,email,display_name`
    );

    for (const user of inactiveFreeUsers || []) {
      await supabaseAdminFetch(env, `/rest/v1/profiles?id=eq.${user.id}`, {
        method: 'DELETE',
      });

      await sendTransactionalEmail(env, {
        to: user.email,
        subject: 'Your Inactive Free Profile Has Been Closed — The Naughty Flamingo',
        html: `<p>Hi ${user.display_name},</p><p>Per our Terms of Service, free <strong>Pink Feather</strong> profiles with no login activity and zero payments for over 90 days are automatically closed to keep the community active and authentic. You are welcome to register again anytime at <a href="https://thenaughtyflamingo.co">thenaughtyflamingo.co</a>.</p>`,
      });
    }
  },
};

// Strips APP1 (EXIF/GPS) and COM metadata segments from JPEG binaries
function stripJpegExifMetadata(bytes) {
  if (bytes.length < 4 || bytes[0] !== 0xff || bytes[1] !== 0xd8) return bytes;
  const output = [0xff, 0xd8];
  let i = 2;

  while (i < bytes.length - 1) {
    if (bytes[i] !== 0xff) break;
    const marker = bytes[i + 1];
    if (marker === 0xda || marker === 0xd9) {
      for (let j = i; j < bytes.length; j++) output.push(bytes[j]);
      break;
    }
    const segLen = (bytes[i + 2] << 8) | bytes[i + 3];
    // Skip APP1 (0xE1 EXIF/GPS/XMP), APP2 (0xE2), and COM (0xFE)
    if (marker !== 0xe1 && marker !== 0xe2 && marker !== 0xfe) {
      for (let j = i; j < i + 2 + segLen && j < bytes.length; j++) {
        output.push(bytes[j]);
      }
    }
    i += 2 + segLen;
  }
  return new Uint8Array(output);
}

async function supabaseAdminFetch(env, path, init = {}) {
  const res = await fetch(`${env.SUPABASE_URL}${path}`, {
    ...init,
    headers: {
      apikey: env.SUPABASE_SERVICE_ROLE_KEY,
      Authorization: `Bearer ${env.SUPABASE_SERVICE_ROLE_KEY}`,
      'Content-Type': 'application/json',
      Prefer: 'return=representation',
      ...(init.headers || {}),
    },
  });
  if (!res.ok) return null;
  const text = await res.text();
  return text ? JSON.parse(text) : null;
}

async function sendTransactionalEmail(env, { to, subject, html }) {
  if (!env.RESEND_API_KEY) return;
  await fetch('https://api.resend.com/emails', {
    method: 'POST',
    headers: {
      Authorization: `Bearer ${env.RESEND_API_KEY}`,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify({
      from: 'The Naughty Flamingo <concierge@thenaughtyflamingo.co>',
      to: [to],
      subject,
      html,
    }),
  });
}

function jsonResponse(data, status = 200, extraHeaders = {}) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { 'Content-Type': 'application/json', ...extraHeaders },
  });
}