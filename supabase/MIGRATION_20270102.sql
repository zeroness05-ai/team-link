-- ============================================================================
-- MIGRATION_20270102.sql
--   Team Link · Teacher Link 통합 마이그레이션 (Supabase 프로젝트 naodrwpqtxrbinjrovjr)
--
--   실행 방법 (1회): Supabase 대시보드 > 왼쪽 [SQL Editor] > New query >
--                    이 파일 전체를 붙여넣고 [Run] 한 번만 누르세요.
--   · 여러 번 실행해도 안전합니다 (idempotent).
--   · publishable(anon) 키로는 DDL(스키마 변경)을 실행할 수 없어 SQL Editor(또는 service_role)에서
--     1회 실행해야 합니다. 이 파일을 실행하기 전에도 두 앱은 안전 기본값으로 정상 동작합니다.
--   · 이 파일 하나가 이전의 아래 SQL 4건을 모두 대체·통합합니다:
--       team_link/supabase/add_team_logo.sql      → teamlink_teams.logo_url
--       team_link/supabase/add_app_feedback.sql   → app_feedback (통합 스키마 1벌)
--       teacher_link/supabase/add_subjects_and_reviews.sql → profiles.subjects ·
--                                                             teacher_reviews · app_feedback
--     (기존의 서로 충돌하던 app_feedback 두 벌은 이 파일의 통합 스키마 하나로 통일)
--
--   주요 내용
--   [A] Teacher Link
--     A-1. profiles.subjects (과목 태그, 최대 3개)
--     A-2. teacher_reviews (후기·답글) + RLS + Realtime
--     A-3. 만 14세 미만 보호자 동의 서버/RLS 강제
--          (tl_is_under14_grade · profiles/enrollments 트리거·정책)
--   [B] Team Link
--     B-1. teamlink_teams.logo_url · formation_json
--     B-2. teamlink_players.share_enabled · share_options · share_expires_at
--     B-3. teamlink_players_guard 재정의 (share_token 회전 허용)
--     B-4. teamlink_get_shared_player 재정의 (v2: 공유 중지/만료/항목별 가림 서버 강제)
--     B-5. RPC teamlink_set_player_share · teamlink_rotate_player_share
--   [C] 공용
--     C-1. app_feedback 통합 테이블 + RLS (anon·로그인 insert / 본인·관리자 select)
-- ============================================================================


-- ============================================================================
-- [A] Teacher Link
-- ============================================================================

-- A-1) profiles.subjects — 선생님 과목·분야 태그 (최대 3개, 기존 sport 는 대표 과목으로 유지)
alter table public.profiles add column if not exists subjects text[] not null default '{}';

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'profiles_subjects_max3') then
    alter table public.profiles
      add constraint profiles_subjects_max3 check (cardinality(subjects) <= 3);
  end if;
end $$;

-- A-2) teacher_reviews — 학생·학부모 후기 (별점 1~5 · 한 줄 200자 · 선생님 답글 200자)
create table if not exists public.teacher_reviews (
  id         uuid primary key default gen_random_uuid(),
  coach_id   uuid not null references public.profiles(id) on delete cascade,
  parent_id  uuid not null references public.profiles(id) on delete cascade,
  rating     integer not null check (rating between 1 and 5),
  content    text not null default '' check (char_length(content) <= 200),
  reply      text check (reply is null or char_length(reply) <= 200),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint teacher_reviews_one_per_parent unique (coach_id, parent_id),
  constraint teacher_reviews_not_self check (coach_id <> parent_id)
);

create index if not exists idx_teacher_reviews_coach on public.teacher_reviews (coach_id, created_at desc);
create index if not exists idx_teacher_reviews_parent on public.teacher_reviews (parent_id);

drop trigger if exists trg_teacher_reviews_updated on public.teacher_reviews;
create trigger trg_teacher_reviews_updated
  before update on public.teacher_reviews
  for each row execute function public.tl_set_updated_at();

create or replace function public.tl_teacher_reviews_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
begin
  if new.coach_id is distinct from old.coach_id
     or new.parent_id is distinct from old.parent_id
     or new.created_at is distinct from old.created_at then
    raise exception 'review coach_id/parent_id cannot be changed';
  end if;
  if uid is null then
    return new; -- SQL Editor(관리자) 실행은 허용
  end if;
  if uid = old.parent_id then
    if new.reply is distinct from old.reply then
      raise exception 'only the coach can write the reply';
    end if;
  elsif uid = old.coach_id then
    if new.rating is distinct from old.rating or new.content is distinct from old.content then
      raise exception 'the coach can only write the reply';
    end if;
  else
    raise exception 'not allowed';
  end if;
  return new;
end;
$$;

drop trigger if exists trg_teacher_reviews_guard on public.teacher_reviews;
create trigger trg_teacher_reviews_guard
  before update on public.teacher_reviews
  for each row execute function public.tl_teacher_reviews_guard();

alter table public.teacher_reviews enable row level security;

drop policy if exists "teacher_reviews_select_all" on public.teacher_reviews;
create policy "teacher_reviews_select_all" on public.teacher_reviews
  for select to anon, authenticated
  using (true);

drop policy if exists "teacher_reviews_insert_linked_parent" on public.teacher_reviews;
create policy "teacher_reviews_insert_linked_parent" on public.teacher_reviews
  for insert to authenticated
  with check (
    parent_id = auth.uid()
    and coach_id <> auth.uid()
    and rating between 1 and 5
    and char_length(coalesce(content, '')) between 1 and 200
    and reply is null
    and exists (
      select 1 from public.enrollments e
       where e.coach_id = teacher_reviews.coach_id
         and e.student_id = auth.uid()
         and e.status <> 'rejected'
    )
  );

drop policy if exists "teacher_reviews_update_parent" on public.teacher_reviews;
create policy "teacher_reviews_update_parent" on public.teacher_reviews
  for update to authenticated
  using (parent_id = auth.uid())
  with check (
    parent_id = auth.uid()
    and rating between 1 and 5
    and char_length(coalesce(content, '')) between 1 and 200
  );

drop policy if exists "teacher_reviews_update_coach_reply" on public.teacher_reviews;
create policy "teacher_reviews_update_coach_reply" on public.teacher_reviews
  for update to authenticated
  using (coach_id = auth.uid())
  with check (coach_id = auth.uid());

drop policy if exists "teacher_reviews_delete_parent" on public.teacher_reviews;
create policy "teacher_reviews_delete_parent" on public.teacher_reviews
  for delete to authenticated
  using (parent_id = auth.uid());

grant select on public.teacher_reviews to anon, authenticated;
grant insert, update, delete on public.teacher_reviews to authenticated;

alter table public.teacher_reviews replica identity full;
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    begin alter publication supabase_realtime add table public.teacher_reviews; exception when duplicate_object then null; end;
  end if;
end $$;

-- A-3) 만 14세 미만 보호자 동의 — 서버/RLS 강제
--   · 학년 기준: 초1~초6, 중1 = 만 14세 미만 (만 7~13세)  /  중2 이상 = 만 14세 이상
--   · 만 14세 미만 student 프로필은 guardian_consent = true 만 허용
--   · 만 14세 미만 enrollment 는 consent_privacy = true + consent_guardian = true 만 허용
create or replace function public.tl_is_under14_grade(p_grade text)
returns boolean
language sql
immutable
set search_path = public
as $$
  select coalesce(p_grade, '') in ('초1', '초2', '초3', '초4', '초5', '초6', '중1');
$$;

-- profiles 가드 재정의: INSERT 도 검사 · UPDATE 불변 필드 보호 · 만 14세 미만 student 동의 강제
create or replace function public.tl_profiles_guard()
returns trigger
language plpgsql
as $$
begin
  if tg_op = 'UPDATE' then
    if new.id is distinct from old.id then
      raise exception 'profile id cannot be changed';
    end if;
    if new.role is distinct from old.role then
      raise exception 'profile role cannot be changed';
    end if;
  end if;
  if new.role = 'student'
     and public.tl_is_under14_grade(new.grade)
     and coalesce(new.guardian_consent, false) = false then
    raise exception 'guardian_consent_required: 만 14세 미만 선수는 보호자(법정대리인) 동의가 필요합니다';
  end if;
  return new;
end;
$$;

drop trigger if exists trg_profiles_guard on public.profiles;
create trigger trg_profiles_guard
  before insert or update on public.profiles
  for each row execute function public.tl_profiles_guard();

drop policy if exists "profiles_insert_own" on public.profiles;
create policy "profiles_insert_own" on public.profiles
  for insert to authenticated
  with check (
    id = auth.uid()
    and (role <> 'student' or public.tl_is_under14_grade(grade) = false or guardian_consent = true)
  );

drop policy if exists "profiles_update_own" on public.profiles;
create policy "profiles_update_own" on public.profiles
  for update to authenticated
  using (id = auth.uid())
  with check (
    id = auth.uid()
    and (role <> 'student' or public.tl_is_under14_grade(grade) = false or guardian_consent = true)
  );

-- enrollments 가드 재정의: INSERT 도 검사 · 동의 없는 신청 차단(만 14세 미만은 보호자 동의 필수)
create or replace function public.tl_enrollments_guard()
returns trigger
language plpgsql
as $$
begin
  if tg_op = 'UPDATE' then
    if new.coach_id is distinct from old.coach_id or new.student_id is distinct from old.student_id then
      raise exception 'enrollment coach_id/student_id cannot be changed';
    end if;
  end if;
  if coalesce(new.consent_privacy, false) = false then
    raise exception 'privacy_consent_required: 개인정보 수집·이용 동의가 필요합니다';
  end if;
  if public.tl_is_under14_grade(new.grade) and coalesce(new.consent_guardian, false) = false then
    raise exception 'guardian_consent_required: 만 14세 미만 선수는 보호자(법정대리인) 동의가 필요합니다';
  end if;
  return new;
end;
$$;

drop trigger if exists trg_enrollments_guard on public.enrollments;
create trigger trg_enrollments_guard
  before insert or update on public.enrollments
  for each row execute function public.tl_enrollments_guard();

drop policy if exists "enrollments_insert_student_pending" on public.enrollments;
create policy "enrollments_insert_student_pending" on public.enrollments
  for insert to authenticated
  with check (
    student_id = auth.uid()
    and status = 'pending'
    and total_sessions = 0
    and completed_sessions = 0
    and consent_privacy = true
    and (public.tl_is_under14_grade(grade) = false or consent_guardian = true)
    and exists (
      select 1 from public.profiles p
       where p.id = auth.uid() and p.role = 'student'
    )
    and exists (
      select 1 from public.profiles c
       where c.id = coach_id and c.role = 'coach'
    )
  );

-- Teacher Link 테이블 권한(이미 부여되어 있지만 누락 대비 명시)
grant select, insert, update, delete on public.profiles to authenticated;
grant select, insert, update, delete on public.enrollments to authenticated;
grant select, insert, update, delete on public.lesson_logs to authenticated;
grant select, insert, update, delete on public.schedule_requests to authenticated;


-- ============================================================================
-- [B] Team Link
-- ============================================================================

-- B-1) 팀 로고 서버 동기화 + 포메이션 보드 저장 컬럼
alter table public.teamlink_teams add column if not exists logo_url text;
alter table public.teamlink_teams add column if not exists formation_json jsonb not null default '{}'::jsonb;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'teamlink_teams_formation_object') then
    alter table public.teamlink_teams
      add constraint teamlink_teams_formation_object check (jsonb_typeof(formation_json) = 'object');
  end if;
end $$;

-- B-2) 학부모 공유 링크 개인정보 보호 컬럼
--   share_enabled   : false 면 공유 중지(기존 링크도 즉시 열리지 않음)
--   share_options   : 항목별 공개 여부 JSON (기본값은 아래 주석의 보수적 기본값)
--       {"name_full":false,"photo":false,"age_grade":false,"body":false,"injury":false,
--        "notes":true,"events":true,"notices":true,"attendance":true}
--   share_expires_at: 만료 시각 (null = 만료 없음)
alter table public.teamlink_players add column if not exists share_enabled boolean not null default true;
alter table public.teamlink_players add column if not exists share_options jsonb not null default '{}'::jsonb;
alter table public.teamlink_players add column if not exists share_expires_at timestamptz;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'teamlink_players_share_options_object') then
    alter table public.teamlink_players
      add constraint teamlink_players_share_options_object check (jsonb_typeof(share_options) = 'object');
  end if;
end $$;

-- B-3) teamlink_players_guard 재정의
--   · share_token 은 여전히 클라이언트가 직접 못 바꾸고,
--     RPC(teamlink_rotate_player_share)가 트랜잭션 안에서 임시 허용 표시를 켤 때만 바꿀 수 있다.
--   · 나머지 기존 보호(team_id 불변 · 만 14세 미만 사진/부상 보호자 동의)는 그대로 유지.
create or replace function public.teamlink_players_guard()
returns trigger
language plpgsql
as $$
begin
  if tg_op = 'UPDATE' then
    if new.team_id is distinct from old.team_id then
      raise exception 'teamlink_players: team_id cannot be changed';
    end if;
    if new.share_token is distinct from old.share_token
       and coalesce(current_setting('teamlink.allow_share_rotate', true), '') <> '1' then
      raise exception 'teamlink_players: share_token cannot be changed';
    end if;
  end if;

  if new.share_token is null then
    new.share_token := gen_random_uuid();
  end if;

  if coalesce(new.age, 0) < 14 then
    if (new.photo_path is not null and new.photo_path <> '')
       or coalesce(new.injury_json ->> 'status', 'ok') <> 'ok' then
      if new.guardian_consent_at is null then
        raise exception 'guardian_consent_required: 만 14세 미만 선수의 사진·부상 정보는 보호자(법정대리인) 동의가 필요합니다';
      end if;
    end if;
  end if;
  return new;
end;
$$;

-- B-4) 실시간 학부모 공유 RPC v2
--   · 공유 중지(share_enabled=false) 또는 만료(share_expires_at < now()) → null
--   · 항목별 선택 공개를 "서버에서" 강제:
--       이름(기본 가림 김○○) · 사진 · 나이/학년 · 키/몸무게 · 부상/컨디션 → 기본 비공개
--       공유 훈련 노트 · 팀 일정 · 팀 공지 · 출석률 → 기본 공개
--   · internal_text(코치 내부 메모) · 초대 이메일 · 다른 선수 정보 · 내부 id/share_token 은 절대 반환하지 않음
create or replace function public.teamlink_get_shared_player(p_token uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_player  public.teamlink_players%rowtype;
  v_team    public.teamlink_teams%rowtype;
  v_notes   jsonb;
  v_history jsonb;
  v_events  jsonb;
  v_notices jsonb;
  v_att     jsonb;
  v_initial jsonb;
  v_opts    jsonb;
  v_name_full boolean; v_photo boolean; v_age_grade boolean; v_body boolean; v_injury boolean;
  v_notes_on boolean; v_events_on boolean; v_notices_on boolean; v_att_on boolean;
  v_name text; v_en text; v_injury_json jsonb;
begin
  if p_token is null then
    return null;
  end if;

  select * into v_player from public.teamlink_players where share_token = p_token;
  if not found then
    return null;
  end if;
  if coalesce(v_player.share_enabled, true) = false then
    return null; -- 공유 중지된 링크
  end if;
  if v_player.share_expires_at is not null and v_player.share_expires_at < now() then
    return null; -- 만료된 링크
  end if;

  select * into v_team from public.teamlink_teams where id = v_player.team_id;
  if not found then
    return null;
  end if;

  v_name_full  := lower(coalesce(v_player.share_options ->> 'name_full', 'false')) = 'true';
  v_photo      := lower(coalesce(v_player.share_options ->> 'photo', 'false')) = 'true';
  v_age_grade  := lower(coalesce(v_player.share_options ->> 'age_grade', 'false')) = 'true';
  v_body       := lower(coalesce(v_player.share_options ->> 'body', 'false')) = 'true';
  v_injury     := lower(coalesce(v_player.share_options ->> 'injury', 'false')) = 'true';
  v_notes_on   := lower(coalesce(v_player.share_options ->> 'notes', 'true')) = 'true';
  v_events_on  := lower(coalesce(v_player.share_options ->> 'events', 'true')) = 'true';
  v_notices_on := lower(coalesce(v_player.share_options ->> 'notices', 'true')) = 'true';
  v_att_on     := lower(coalesce(v_player.share_options ->> 'attendance', 'true')) = 'true';

  v_opts := jsonb_build_object(
    'name_full', v_name_full, 'photo', v_photo, 'age_grade', v_age_grade, 'body', v_body, 'injury', v_injury,
    'notes', v_notes_on, 'events', v_events_on, 'notices', v_notices_on, 'attendance', v_att_on
  );

  -- 이름: 기본 가림 (김지훈 → 김○○)
  if v_name_full then
    v_name := v_player.name;
  else
    v_name := left(coalesce(v_player.name, ''), 1) || repeat('○', greatest(1, char_length(coalesce(v_player.name, '')) - 1));
  end if;
  v_en := case when v_name_full then coalesce(v_player.en_name, '') else '' end;
  v_injury_json := case when v_injury
                        then coalesce(v_player.injury_json, '{"status":"ok","part":"","returnDate":""}'::jsonb)
                        else '{"status":"ok","part":"","returnDate":""}'::jsonb end;

  -- 공유 노트: shared_text / good_tags / next_tags 만. internal_text 는 절대 넣지 않음.
  if v_notes_on then
    select coalesce(jsonb_agg(jsonb_build_object(
             'date',        to_char(n.date, 'YYYY-MM-DD'),
             'good_tags',   to_jsonb(n.good_tags),
             'next_tags',   to_jsonb(n.next_tags),
             'shared_text', n.shared_text
           ) order by n.date desc, n.created_at desc), '[]'::jsonb)
      into v_notes
      from public.teamlink_notes n
     where n.player_id = v_player.id
       and (
         coalesce(n.shared_text, '') <> ''
         or coalesce(array_length(n.good_tags, 1), 0) > 0
         or coalesce(array_length(n.next_tags, 1), 0) > 0
       );
  else
    v_notes := '[]'::jsonb;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'date',   to_char(h.date, 'YYYY-MM-DD'),
           'label',  h.label,
           'height', case when v_body then h.height else 0 end,
           'weight', case when v_body then h.weight else 0 end,
           'stats',  h.stats_json,
           'ovr',    h.ovr
         ) order by h.date asc, h.created_at asc), '[]'::jsonb)
    into v_history
    from public.teamlink_player_history h
   where h.player_id = v_player.id;

  if v_events_on then
    select coalesce(jsonb_agg(jsonb_build_object(
             'date',       to_char(e.date, 'YYYY-MM-DD'),
             'start_time', e.start_time,
             'end_time',   e.end_time,
             'kind',       e.kind,
             'title',      e.title,
             'location',   e.location
           ) order by e.date asc, e.start_time asc), '[]'::jsonb)
      into v_events
      from public.teamlink_events e
     where e.team_id = v_team.id;
  else
    v_events := '[]'::jsonb;
  end if;

  if v_notices_on then
    select coalesce(jsonb_agg(jsonb_build_object(
             'date', to_char(n.date, 'YYYY-MM-DD'),
             'text', n.text
           ) order by n.date desc, n.created_at desc), '[]'::jsonb)
      into v_notices
      from public.teamlink_notices n
     where n.team_id = v_team.id;
  else
    v_notices := '[]'::jsonb;
  end if;

  if v_att_on then
    select coalesce(jsonb_agg(jsonb_build_object(
             'event_id', a.event_id,
             'date',     to_char(e.date, 'YYYY-MM-DD'),
             'status',   a.status
           )), '[]'::jsonb)
      into v_att
      from public.teamlink_attendance a
      join public.teamlink_events e on e.id = a.event_id
     where a.player_id = v_player.id
       and a.team_id = v_team.id;
  else
    v_att := '[]'::jsonb;
  end if;

  v_initial := case
    when v_player.initial_json is not null and v_player.initial_json <> '{}'::jsonb then
      case when v_body then v_player.initial_json
           else jsonb_set(jsonb_set(v_player.initial_json, '{height}', '0'::jsonb), '{weight}', '0'::jsonb) end
    else jsonb_build_object(
      'date',   to_char(v_player.created_at, 'YYYY-MM-DD'),
      'stats',  v_player.stats_json,
      'height', case when v_body then v_player.height else 0 end,
      'weight', case when v_body then v_player.weight else 0 end
    )
  end;

  return jsonb_build_object(
    'v', 2,
    'privacy', v_opts,
    'player', jsonb_build_object(
      'name',          v_name,
      'en_name',       v_en,
      'num',           v_player.num,
      'pos',           v_player.pos,
      'foot',          v_player.foot,
      'weak_foot',     v_player.weak_foot,
      'grade',         case when v_age_grade then v_player.grade else '' end,
      'age',           case when v_age_grade then v_player.age else 0 end,
      'height',        case when v_body then v_player.height else 0 end,
      'weight',        case when v_body then v_player.weight else 0 end,
      'stats',         v_player.stats_json,
      'tier_override', v_player.tier_override,
      'tone',          v_player.tone,
      'pose',          v_player.pose,
      'kit',           v_player.kit,
      'photo',         case when v_photo then v_player.photo_path else null end,
      'injury',        v_injury_json
    ),
    'team', jsonb_build_object(
      'name',       v_team.name,
      'age_group',  v_team.age_group,
      'region',     v_team.region,
      'coach_name', v_team.coach_name,
      'color',      v_team.color
    ),
    'initial',    v_initial,
    'notes',      v_notes,
    'history',    v_history,
    'events',     v_events,
    'notices',    v_notices,
    'attendance', v_att
  );
end;
$$;

revoke all on function public.teamlink_get_shared_player(uuid) from public;
grant execute on function public.teamlink_get_shared_player(uuid) to anon, authenticated;

-- B-5) 공유 설정 변경 · 링크 재발급 RPC (팀 코치/총감독만)
create or replace function public.teamlink_set_player_share(
  p_player uuid,
  p_enabled boolean default null,
  p_options jsonb default null,
  p_expire_days integer default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_player public.teamlink_players%rowtype;
  v_clean  jsonb;
  v_exp    timestamptz;
begin
  if auth.uid() is null then
    raise exception 'not authenticated';
  end if;
  select * into v_player from public.teamlink_players where id = p_player for update;
  if not found then
    raise exception 'player_not_found';
  end if;
  if not public.teamlink_is_team_coach(v_player.team_id) then
    raise exception 'not_allowed: 이 팀의 코치만 공유 설정을 바꿀 수 있어요';
  end if;

  v_clean := coalesce(v_player.share_options, '{}'::jsonb);
  if p_options is not null and jsonb_typeof(p_options) = 'object' then
    v_clean := jsonb_build_object(
      'name_full',  lower(coalesce(p_options ->> 'name_full',  v_clean ->> 'name_full',  'false')) = 'true',
      'photo',      lower(coalesce(p_options ->> 'photo',      v_clean ->> 'photo',      'false')) = 'true',
      'age_grade',  lower(coalesce(p_options ->> 'age_grade',  v_clean ->> 'age_grade',  'false')) = 'true',
      'body',       lower(coalesce(p_options ->> 'body',       v_clean ->> 'body',       'false')) = 'true',
      'injury',     lower(coalesce(p_options ->> 'injury',     v_clean ->> 'injury',     'false')) = 'true',
      'notes',      lower(coalesce(p_options ->> 'notes',      v_clean ->> 'notes',      'true'))  = 'true',
      'events',     lower(coalesce(p_options ->> 'events',     v_clean ->> 'events',     'true'))  = 'true',
      'notices',    lower(coalesce(p_options ->> 'notices',    v_clean ->> 'notices',    'true'))  = 'true',
      'attendance', lower(coalesce(p_options ->> 'attendance', v_clean ->> 'attendance', 'true'))  = 'true'
    );
  end if;

  v_exp := v_player.share_expires_at;
  if p_expire_days is not null then
    if p_expire_days = 0 then
      v_exp := null;                                              -- 만료 없음
    elsif p_expire_days > 0 then
      v_exp := now() + (p_expire_days::text || ' days')::interval; -- N일 뒤 만료
    end if;                                                       -- null·음수 = 기존 만료 유지
  end if;

  update public.teamlink_players
     set share_enabled    = coalesce(p_enabled, v_player.share_enabled),
         share_options    = coalesce(v_clean, v_player.share_options),
         share_expires_at = v_exp
   where id = p_player
   returning * into v_player;

  return jsonb_build_object(
    'ok', true,
    'share_enabled', v_player.share_enabled,
    'share_options', v_player.share_options,
    'share_expires_at', v_player.share_expires_at,
    'share_token', v_player.share_token
  );
end;
$$;

create or replace function public.teamlink_rotate_player_share(p_player uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_player public.teamlink_players%rowtype;
  v_new    uuid;
begin
  if auth.uid() is null then
    raise exception 'not authenticated';
  end if;
  select * into v_player from public.teamlink_players where id = p_player for update;
  if not found then
    raise exception 'player_not_found';
  end if;
  if not public.teamlink_is_team_coach(v_player.team_id) then
    raise exception 'not_allowed: 이 팀의 코치만 공유 링크를 재발급할 수 있어요';
  end if;

  v_new := gen_random_uuid();
  -- 트리거(teamlink_players_guard)는 이 트랜잭션 안에서만 share_token 변경을 허용한다
  perform set_config('teamlink.allow_share_rotate', '1', true);
  update public.teamlink_players
     set share_token = v_new,
         share_enabled = true
   where id = p_player;
  perform set_config('teamlink.allow_share_rotate', '0', true);

  return jsonb_build_object('ok', true, 'share_token', v_new);
end;
$$;

revoke all on function public.teamlink_set_player_share(uuid, boolean, jsonb, integer) from public;
grant execute on function public.teamlink_set_player_share(uuid, boolean, jsonb, integer) to authenticated;
revoke all on function public.teamlink_rotate_player_share(uuid) from public;
grant execute on function public.teamlink_rotate_player_share(uuid) to authenticated;


-- ============================================================================
-- [C] 공용 app_feedback — 통합 스키마 1벌 (Team Link · Teacher Link)
--   · 2027-01-02 실DB 확인: app_feedback 테이블 없음 → 여기서 처음 생성
--   · 컬럼: app_name · user_id · user_role · kind · content · contact · page · created_at
--   · RLS: insert = anon + authenticated (비로그인은 user_id null 강제)
--          select = 본인(user_id = auth.uid()) 또는 관리자만
--          update / delete 정책 없음
-- ============================================================================
create table if not exists public.app_feedback (
  id         uuid primary key default gen_random_uuid(),
  app_name   text not null check (app_name in ('team-link', 'teacher-link')),
  user_id    uuid references auth.users(id) on delete set null,
  user_role  text,
  kind       text not null check (kind in ('오류', '불편', '아이디어')),
  content    text not null check (char_length(content) between 1 and 300),
  contact    text check (contact is null or char_length(contact) <= 60),
  page       text check (page is null or char_length(page) <= 200),
  created_at timestamptz not null default now()
);

comment on table  public.app_feedback is '앱 사용자 건의·오류 제보 공용 접수함 (Team Link · Teacher Link)';
comment on column public.app_feedback.app_name  is '어느 앱에서 보낸 제보인지 (team-link / teacher-link)';
comment on column public.app_feedback.user_role is '보낸 사람 역할 (coach / parent / student)';
comment on column public.app_feedback.kind      is '제보 종류: 오류 | 불편 | 아이디어';
comment on column public.app_feedback.content   is '제보 내용 (1~300자)';
comment on column public.app_feedback.contact   is '선택 연락처 (최대 60자)';
comment on column public.app_feedback.page      is '제보가 보내진 화면 경로';
comment on column public.app_feedback.user_id   is '보낸 사람 auth.users.id (비로그인이면 null)';

create index if not exists idx_app_feedback_app_created on public.app_feedback (app_name, created_at desc);
create index if not exists idx_app_feedback_created on public.app_feedback (created_at desc);
create index if not exists idx_app_feedback_user on public.app_feedback (user_id);

alter table public.app_feedback enable row level security;

-- 이전 두 벌의 정책 이름이 남아 있으면 정리
drop policy if exists "app_feedback_insert_anyone" on public.app_feedback;
drop policy if exists "app_feedback_insert_authenticated" on public.app_feedback;
drop policy if exists "app_feedback_select_own" on public.app_feedback;
drop policy if exists "app_feedback_select_admin" on public.app_feedback;
drop policy if exists "app_feedback_insert_anon" on public.app_feedback;
drop policy if exists "app_feedback_insert_auth" on public.app_feedback;

create policy "app_feedback_insert_anon" on public.app_feedback
  for insert to anon
  with check (
    app_name in ('team-link', 'teacher-link')
    and user_id is null
    and kind in ('오류', '불편', '아이디어')
    and char_length(coalesce(content, '')) between 1 and 300
    and (contact is null or char_length(contact) <= 60)
    and (page is null or char_length(page) <= 200)
  );

drop policy if exists "app_feedback_insert_auth" on public.app_feedback;
create policy "app_feedback_insert_auth" on public.app_feedback
  for insert to authenticated
  with check (
    app_name in ('team-link', 'teacher-link')
    and (user_id is null or user_id = auth.uid())
    and kind in ('오류', '불편', '아이디어')
    and char_length(coalesce(content, '')) between 1 and 300
    and (contact is null or char_length(contact) <= 60)
    and (page is null or char_length(page) <= 200)
  );

drop policy if exists "app_feedback_select_own" on public.app_feedback;
create policy "app_feedback_select_own" on public.app_feedback
  for select to authenticated
  using (user_id = auth.uid());

drop policy if exists "app_feedback_select_admin" on public.app_feedback;
create policy "app_feedback_select_admin" on public.app_feedback
  for select to authenticated
  using (
    coalesce(auth.jwt() -> 'app_metadata' ->> 'role', '') = 'admin'
    or lower(coalesce(auth.jwt() ->> 'email', '')) = 'zeroness05@gmail.com'
  );

grant insert on public.app_feedback to anon, authenticated;
grant select on public.app_feedback to authenticated;
grant all on public.app_feedback to service_role;

-- ============================================================================
-- 확인용 (선택) — 아래를 따로 실행하면 적용 상태를 확인할 수 있습니다
--   select column_name from information_schema.columns
--    where table_schema='public' and table_name='profiles' and column_name='subjects';
--   select table_name from information_schema.tables
--    where table_schema='public' and table_name in ('teacher_reviews','app_feedback');
--   select column_name from information_schema.columns
--    where table_schema='public' and table_name='teamlink_players'
--      and column_name in ('share_enabled','share_options','share_expires_at');
--   select column_name from information_schema.columns
--    where table_schema='public' and table_name='teamlink_teams'
--      and column_name in ('logo_url','formation_json');
--   select column_name from information_schema.columns
--    where table_schema='public' and table_name='teamlink_players'
--      and column_name in ('share_enabled','share_options','share_expires_at');
--   select proname from pg_proc where proname in
--     ('teamlink_get_shared_player','teamlink_set_player_share','teamlink_rotate_player_share','tl_is_under14_grade');
-- ============================================================================
