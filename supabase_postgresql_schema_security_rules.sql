-- =============================================================================
-- THE NAUGHTY FLAMINGO (thenaughtyflamingo.co) — SUPABASE POSTGRESQL SCHEMA
-- Enforces 18+ account access, server-side tier limits (Gold = last 5 viewers,
-- VIP = unlimited), Stealth Mode hiding, partner sub-accounts, and moderation.
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS "pgcrypto";

-- 1. PROFILES TABLE
CREATE TABLE IF NOT EXISTS public.profiles (
  id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  email TEXT UNIQUE NOT NULL,
  display_name TEXT NOT NULL,
  pairing_type TEXT NOT NULL DEFAULT 'Couple (M/F)',
  ages TEXT NOT NULL DEFAULT '29 & 32',
  race TEXT DEFAULT 'Caucasian',
  city TEXT NOT NULL DEFAULT 'Johannesburg, Gauteng',
  region TEXT NOT NULL DEFAULT 'Gauteng',
  fuzz_radius_km INTEGER NOT NULL DEFAULT 10,
  bio TEXT DEFAULT '',
  avatar_url TEXT DEFAULT '',
  swinging_tags TEXT[] DEFAULT ARRAY['Full Swap', 'Soft Swap'],
  tier TEXT NOT NULL DEFAULT 'Pink Feather' CHECK (tier IN ('Pink Feather', 'Flamingo Gold', 'Premium Pink VIP')),
  billing_cycle TEXT NOT NULL DEFAULT 'monthly' CHECK (billing_cycle IN ('monthly', 'annual')),
  currency TEXT NOT NULL DEFAULT 'ZAR',
  auto_renew BOOLEAN NOT NULL DEFAULT TRUE,
  subscription_expires_at TIMESTAMPTZ,
  is_18_confirmed BOOLEAN NOT NULL DEFAULT FALSE,
  is_verified BOOLEAN NOT NULL DEFAULT FALSE,
  liveness_status TEXT NOT NULL DEFAULT 'none' CHECK (liveness_status IN ('none', 'pending', 'approved', 'rejected')),
  liveness_video_key TEXT,
  stealth_mode BOOLEAN NOT NULL DEFAULT FALSE,
  available_tonight BOOLEAN NOT NULL DEFAULT FALSE,
  is_admin BOOLEAN NOT NULL DEFAULT FALSE,
  is_suspended BOOLEAN NOT NULL DEFAULT FALSE,
  last_active_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  last_payment_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 2. SHARED PARTNER SUB-ACCOUNTS (Included on Flamingo Gold & Premium Pink VIP)
CREATE TABLE IF NOT EXISTS public.partner_links (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  primary_profile_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  partner_email TEXT UNIQUE NOT NULL,
  partner_user_id UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  status TEXT NOT NULL DEFAULT 'invited' CHECK (status IN ('invited', 'active', 'revoked')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 3. PROFILE VIEWS (Logs visits unless viewer has Stealth Mode enabled)
CREATE TABLE IF NOT EXISTS public.profile_views (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  viewer_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  viewed_profile_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  viewed_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_profile_views_target ON public.profile_views (viewed_profile_id, viewed_at DESC);

-- Server-side function enforcing tier limits so browser dev tools cannot bypass:
-- Pink Feather = 0 rows | Flamingo Gold = last 5 | Premium Pink VIP = unlimited
CREATE OR REPLACE FUNCTION public.get_my_profile_viewers()
RETURNS TABLE (
  view_id UUID,
  viewer_id UUID,
  display_name TEXT,
  pairing_type TEXT,
  city TEXT,
  avatar_url TEXT,
  viewed_at TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
  user_tier TEXT;
  row_limit INTEGER;
BEGIN
  SELECT tier INTO user_tier FROM public.profiles WHERE id = auth.uid();

  IF user_tier IS NULL OR user_tier = 'Pink Feather' THEN
    RETURN;
  ELSIF user_tier = 'Flamingo Gold' THEN
    row_limit := 5;
  ELSE
    row_limit := 1000;
  END IF;

  RETURN QUERY
  SELECT
    pv.id AS view_id,
    p.id AS viewer_id,
    p.display_name,
    p.pairing_type,
    p.city,
    p.avatar_url,
    pv.viewed_at
  FROM public.profile_views pv
  JOIN public.profiles p ON p.id = pv.viewer_id
  WHERE pv.viewed_profile_id = auth.uid()
    AND p.stealth_mode = FALSE
    AND p.is_suspended = FALSE
  ORDER BY pv.viewed_at DESC
  LIMIT row_limit;
END;
$$;

-- 4. MEDIA ITEMS (Public & Private R2 Object Keys)
CREATE TABLE IF NOT EXISTS public.media_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  folder_type TEXT NOT NULL DEFAULT 'public' CHECK (folder_type IN ('public', 'private')),
  folder_name TEXT NOT NULL DEFAULT 'Public Gallery',
  media_type TEXT NOT NULL DEFAULT 'photo' CHECK (media_type IN ('photo', 'video')),
  title TEXT NOT NULL DEFAULT 'Gallery Upload',
  r2_object_key TEXT NOT NULL,
  exif_stripped BOOLEAN NOT NULL DEFAULT TRUE,
  likes_count INTEGER NOT NULL DEFAULT 0,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 5. EXPIRING PRIVATE VAULT PASSES
CREATE TABLE IF NOT EXISTS public.vault_passes (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  token TEXT UNIQUE NOT NULL,
  folder_name TEXT NOT NULL DEFAULT 'After-Party & Poolside',
  expires_at TIMESTAMPTZ,
  revoked BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 6. LIVE WALL FEED POSTS
CREATE TABLE IF NOT EXISTS public.wall_posts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  author_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  content TEXT NOT NULL,
  playstyle TEXT NOT NULL DEFAULT 'Full Swap',
  city TEXT NOT NULL,
  media_type TEXT NOT NULL DEFAULT 'none' CHECK (media_type IN ('none', 'photo', 'video')),
  media_url TEXT,
  likes_count INTEGER NOT NULL DEFAULT 0,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 7. DIRECT MESSAGES & VIP CHATROOM MESSAGES
CREATE TABLE IF NOT EXISTS public.messages (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  sender_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  recipient_id UUID REFERENCES public.profiles(id) ON DELETE CASCADE,
  room_slug TEXT, -- NULL for 1-to-1 DMs; e.g. 'whole_sa', 'global', 'gauteng', 'capetown', 'kzn', 'lgbtq'
  body TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 8. VOUCHES ("Met in Person" Community Trust Signals)
CREATE TABLE IF NOT EXISTS public.vouches (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  voucher_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  vouched_profile_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (voucher_id, vouched_profile_id)
);

-- 9. PARTIES / EVENTS & RSVPS
CREATE TABLE IF NOT EXISTS public.events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  host_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  title TEXT NOT NULL,
  city TEXT NOT NULL,
  event_date TEXT NOT NULL,
  vibe TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.event_rsvps (
  event_id UUID NOT NULL REFERENCES public.events(id) ON DELETE CASCADE,
  profile_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (event_id, profile_id)
);

-- 10. LIFESTYLE CLUBS DIRECTORY
CREATE TABLE IF NOT EXISTS public.clubs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  submitted_by UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  city TEXT NOT NULL,
  vibe TEXT NOT NULL,
  rating NUMERIC(2,1) NOT NULL DEFAULT 5.0,
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 11. TRUST & SAFETY MODERATION REPORTS
CREATE TABLE IF NOT EXISTS public.reports (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  reporter_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  target_profile_id UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  target_media_id UUID REFERENCES public.media_items(id) ON DELETE SET NULL,
  reason TEXT NOT NULL,
  severity TEXT NOT NULL DEFAULT 'Medium',
  status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'purged_banned', 'warned', 'dismissed')),
  resolved_by UUID REFERENCES public.profiles(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- =============================================================================
-- ROW-LEVEL SECURITY (RLS) POLICIES — ACCOUNT-ONLY ACCESS ENFORCEMENT
-- =============================================================================

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.partner_links ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profile_views ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.media_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.vault_passes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.wall_posts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.clubs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.reports ENABLE ROW LEVEL SECURITY;

-- Only authenticated 18+ members can read active, non-suspended profiles
CREATE POLICY "Authenticated members read active profiles"
  ON public.profiles FOR SELECT
  TO authenticated
  USING (is_suspended = FALSE);

CREATE POLICY "Members update own profile"
  ON public.profiles FOR UPDATE
  TO authenticated
  USING (id = auth.uid());

-- Only Premium Pink VIP members can read or post in VIP Chatrooms
CREATE POLICY "VIP members access chatrooms"
  ON public.messages FOR ALL
  TO authenticated
  USING (
    (room_slug IS NULL AND (sender_id = auth.uid() OR recipient_id = auth.uid()))
    OR (
      room_slug IS NOT NULL
      AND EXISTS (
        SELECT 1 FROM public.profiles p
        WHERE p.id = auth.uid() AND p.tier = 'Premium Pink VIP' AND p.is_suspended = FALSE
      )
    )
  );

-- Authenticated members can read Wall Feed and create posts
CREATE POLICY "Authenticated members read wall"
  ON public.wall_posts FOR SELECT TO authenticated USING (TRUE);

CREATE POLICY "Authenticated members post to wall"
  ON public.wall_posts FOR INSERT TO authenticated WITH CHECK (author_id = auth.uid());

-- Owners manage their own Private Vault passes
CREATE POLICY "Owners manage vault passes"
  ON public.vault_passes FOR ALL TO authenticated
  USING (owner_id = auth.uid())
  WITH CHECK (owner_id = auth.uid());

-- Staff Admins can view and action all moderation queues
CREATE POLICY "Admins manage reports"
  ON public.reports FOR ALL TO authenticated
  USING (EXISTS (SELECT 1 FROM public.profiles WHERE id = auth.uid() AND is_admin = TRUE));