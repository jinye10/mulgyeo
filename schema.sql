-- =========================================================
-- 물결 MVP 데이터베이스
-- setup-supabase.sh 가 자동으로 실행 (또는 SQL Editor 에 붙여넣고 Run)
-- 여러 번 실행해도 안전합니다
-- =========================================================

create extension if not exists pgcrypto;

-- ---------- 테이블 ----------

-- 강사 (회원가입하면 자동으로 한 줄 생김)
create table if not exists public.teachers (
  id uuid primary key references auth.users(id) on delete cascade,
  name text not null,
  created_at timestamptz not null default now()
);

-- 표준 드릴 목록 (영법·단계별)
create table if not exists public.drills (
  id serial primary key,
  level text not null,          -- 예: '자유형 2단계'
  level_order int not null,     -- 단계 정렬 순서
  name text not null,           -- 예: '측면 호흡'
  sort int not null             -- 단계 안에서의 순서
);

-- 반
create table if not exists public.classes (
  id uuid primary key default gen_random_uuid(),
  teacher_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name text not null,           -- 예: '중급반'
  schedule text,                -- 예: '화목 17:00'
  created_at timestamptz not null default now()
);

-- 회원(아이)
create table if not exists public.students (
  id uuid primary key default gen_random_uuid(),
  class_id uuid not null references public.classes(id) on delete cascade,
  name text not null,
  age int,
  level text not null,
  report_token uuid not null unique default gen_random_uuid(),  -- 학부모 리포트 링크용 비밀 키
  created_at timestamptz not null default now()
);

-- 수업 1회 기록 (코멘트·영상)
create table if not exists public.sessions (
  id uuid primary key default gen_random_uuid(),
  student_id uuid not null references public.students(id) on delete cascade,
  lesson_date date not null default current_date,
  comment text,
  video_path text,
  input_seconds int,            -- 강사가 이 회원 기록에 쓴 시간(초): 입력 부담 기준 마련용
  created_at timestamptz not null default now(),
  unique (student_id, lesson_date)
);

-- 드릴별 체크 (완료 / 진행 / 미실시)
create table if not exists public.records (
  id bigserial primary key,
  student_id uuid not null references public.students(id) on delete cascade,
  drill_id int not null references public.drills(id),
  lesson_date date not null,
  status text not null check (status in ('done', 'doing', 'none')),
  unique (student_id, drill_id, lesson_date)
);

-- 학부모 체감도 설문
create table if not exists public.surveys (
  id bigserial primary key,
  student_id uuid not null references public.students(id) on delete cascade,
  answer text not null check (answer in ('yes', 'same', 'no')),
  month text default to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM'),  -- 아이 1명당 한 달 1회
  created_at timestamptz not null default now()
);

-- 이미 설치된 경우: 월 칸 추가 · 같은 달 중복 응답은 마지막 것만 남김
alter table public.surveys add column if not exists month text;
update public.surveys set month = to_char(created_at at time zone 'Asia/Seoul', 'YYYY-MM') where month is null;
delete from public.surveys a using public.surveys b
  where a.student_id = b.student_id and a.month = b.month and a.id < b.id;
alter table public.surveys alter column month set default to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM');
alter table public.surveys alter column month set not null;
create unique index if not exists surveys_one_per_month on public.surveys (student_id, month);

-- 강사 피드백 전화 시간 (MVP 성공 기준 ②: 하루 평균 분, 주 1회 기록)
create table if not exists public.call_logs (
  id bigserial primary key,
  teacher_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  week_start date not null,                 -- 그 주 월요일
  minutes_per_day int not null check (minutes_per_day between 0 and 600),
  created_at timestamptz not null default now(),
  unique (teacher_id, week_start)
);

-- 수업 캘린더: 그날만 바뀌는 일정 (휴강·보강·대회 등)
-- 매주 반복되는 시간표는 classes.schedule 로 자동 표시되고, 여기에는 예외 일정만 저장
create table if not exists public.class_events (
  id uuid primary key default gen_random_uuid(),
  teacher_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  class_id uuid references public.classes(id) on delete cascade,  -- 비우면 전체 반
  event_date date not null,
  kind text not null check (kind in ('off', 'extra', 'etc')),     -- 휴강 · 보강 · 기타
  start_time text,                                                -- 예: '15:00' (휴강은 비워도 됨)
  title text,                                                     -- 예: '수영장 점검', '구청장배 대회'
  created_at timestamptz not null default now()
);
create index if not exists class_events_by_date on public.class_events (teacher_id, event_date);

-- ---------- 회원가입 시 강사 정보 자동 생성 ----------

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.teachers (id, name)
  values (new.id, coalesce(new.raw_user_meta_data ->> 'name', '강사'));
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------- 권한 (Data API) ----------
grant usage on schema public to anon, authenticated;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant usage, select on all sequences in schema public to authenticated;

-- ---------- 보안 규칙 (강사는 자기 반·회원만 보고 고칠 수 있음) ----------

alter table public.teachers enable row level security;
alter table public.drills   enable row level security;
alter table public.classes  enable row level security;
alter table public.students enable row level security;
alter table public.sessions enable row level security;
alter table public.records  enable row level security;
alter table public.surveys  enable row level security;
alter table public.call_logs enable row level security;
alter table public.class_events enable row level security;

create or replace function public.owns_student(sid uuid)
returns boolean language sql security definer stable set search_path = public as $$
  select exists (
    select 1 from students s join classes c on c.id = s.class_id
    where s.id = sid and c.teacher_id = auth.uid()
  );
$$;

drop policy if exists "teacher: own row" on public.teachers;
create policy "teacher: own row" on public.teachers
  for all to authenticated using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "drills: read" on public.drills;
create policy "drills: read" on public.drills
  for select to authenticated using (true);

drop policy if exists "classes: own" on public.classes;
create policy "classes: own" on public.classes
  for all to authenticated using (teacher_id = auth.uid()) with check (teacher_id = auth.uid());

drop policy if exists "students: own" on public.students;
create policy "students: own" on public.students
  for all to authenticated
  using (exists (select 1 from classes c where c.id = class_id and c.teacher_id = auth.uid()))
  with check (exists (select 1 from classes c where c.id = class_id and c.teacher_id = auth.uid()));

drop policy if exists "sessions: own" on public.sessions;
create policy "sessions: own" on public.sessions
  for all to authenticated using (owns_student(student_id)) with check (owns_student(student_id));

drop policy if exists "records: own" on public.records;
create policy "records: own" on public.records
  for all to authenticated using (owns_student(student_id)) with check (owns_student(student_id));

drop policy if exists "call_logs: own" on public.call_logs;
create policy "call_logs: own" on public.call_logs
  for all to authenticated using (teacher_id = auth.uid()) with check (teacher_id = auth.uid());

drop policy if exists "class_events: own" on public.class_events;
create policy "class_events: own" on public.class_events
  for all to authenticated
  using (teacher_id = auth.uid())
  with check (teacher_id = auth.uid() and (class_id is null or exists (select 1 from classes c where c.id = class_id and c.teacher_id = auth.uid())));

drop policy if exists "surveys: own read" on public.surveys;
create policy "surveys: own read" on public.surveys
  for select to authenticated using (owns_student(student_id));

-- ---------- 학부모용: 로그인 없이 링크(비밀 키)로만 리포트 조회 ----------

create or replace function public.get_report(p_token uuid)
returns json language sql security definer stable set search_path = public as $$
  select json_build_object(
    'student',      json_build_object('name', s.name, 'age', s.age, 'level', s.level),
    'class_name',   c.name,
    'teacher_name', t.name,
    'drills',   (select coalesce(json_agg(json_build_object('id', d.id, 'name', d.name) order by d.sort), '[]'::json)
                 from drills d where d.level = s.level),
    -- 수료증용: 지금 단계까지의 모든 드릴 (이전 단계 수료 여부 계산)
    'all_drills', (select coalesce(json_agg(json_build_object('id', d.id, 'name', d.name, 'level', d.level, 'level_order', d.level_order)
                 order by d.level_order, d.sort), '[]'::json)
                 from drills d where d.level_order <= coalesce((select max(level_order) from drills where level = s.level), 0)),
    'records',  (select coalesce(json_agg(json_build_object('drill_id', r.drill_id, 'date', r.lesson_date, 'status', r.status)
                 order by r.lesson_date), '[]'::json)
                 from records r where r.student_id = s.id),
    'sessions', (select coalesce(json_agg(json_build_object('date', x.lesson_date, 'comment', x.comment, 'video_path', x.video_path)
                 order by x.lesson_date), '[]'::json)
                 from sessions x where x.student_id = s.id)
  )
  from students s
  join classes c on c.id = s.class_id
  left join teachers t on t.id = c.teacher_id
  where s.report_token = p_token;
$$;

create or replace function public.submit_survey(p_token uuid, p_answer text)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into surveys (student_id, answer)
  select id, p_answer from students where report_token = p_token
  on conflict (student_id, month) do update set answer = excluded.answer, created_at = now();
end $$;

grant execute on function public.get_report(uuid) to anon, authenticated;
grant execute on function public.submit_survey(uuid, text) to anon, authenticated;

-- ---------- 영상 저장소 ----------
-- 영상 주소에 아이별 비밀 키가 들어가서, 리포트 링크를 받은 사람만 볼 수 있음
-- (목록 조회는 막혀 있어 다른 아이 영상을 찾아볼 수 없음)

insert into storage.buckets (id, name, public, file_size_limit)
values ('videos', 'videos', true, 52428800)   -- 1개 최대 50MB
on conflict (id) do nothing;

drop policy if exists "videos: teachers upload" on storage.objects;
create policy "videos: teachers upload" on storage.objects
  for insert to authenticated with check (bucket_id = 'videos');

-- ---------- 표준 드릴 목록 (초기값, 자유롭게 고쳐서 사용) ----------

insert into public.drills (level, level_order, name, sort)
select * from (values
  ('자유형 1단계', 1, '물 적응 · 음파 호흡',        1),
  ('자유형 1단계', 1, '벽 잡고 발차기',             2),
  ('자유형 1단계', 1, '킥판 발차기',                3),
  ('자유형 1단계', 1, '킥판 발차기 + 정면 호흡',    4),
  ('자유형 2단계', 2, '킥판 측면 호흡',             1),
  ('자유형 2단계', 2, '한 팔 자유형 (킥판)',        2),
  ('자유형 2단계', 2, '자유형 팔 동작',             3),
  ('자유형 2단계', 2, '팔 동작 + 호흡 맞추기',      4),
  ('자유형 2단계', 2, '자유형 12.5m',               5),
  ('자유형 3단계', 3, '자유형 25m 완주',            1),
  ('자유형 3단계', 3, '양측 호흡',                  2),
  ('자유형 3단계', 3, '스트림라인 출발',            3),
  ('배영 1단계',   4, '누워 뜨기',                  1),
  ('배영 1단계',   4, '배영 발차기 (킥판 안고)',    2),
  ('배영 1단계',   4, '배영 발차기 12.5m',          3),
  ('배영 2단계',   5, '배영 한 팔 동작',            1),
  ('배영 2단계',   5, '배영 팔 동작',               2),
  ('배영 2단계',   5, '배영 25m 완주',              3)
) as v(level, level_order, name, sort)
where not exists (select 1 from public.drills);
