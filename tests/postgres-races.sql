-- Run only in the disposable cluster created by postgres-races.sh.
create extension dblink;
set statement_timeout = '20s';
do $$
begin
  if (select count(*) from user_profiles) <> 2
    or not exists (select from user_profiles where user_id='00000000-0000-0000-0000-000000000001' and tier='free' and not is_admin)
    or not exists (select from user_profiles where user_id='00000000-0000-0000-0000-000000000002' and tier='paid1' and is_admin) then
    raise exception 'backfill did not preserve both expected profiles';
  end if;
end $$;

-- The competing connection returns its precise SQLSTATE even for an expected rollback.
create function public.test_write(command text) returns text language plpgsql as $$
begin
  execute command;
  return '00000';
exception when others then
  return sqlstate;
end $$;

-- Hold the first successful write open until PostgreSQL reports that the second
-- connection is actually waiting for it. This also catches missing row locks.
create procedure public.test_race(first_sql text, second_sql text, expected text, operator_first boolean default false, independent_trips boolean default false)
language plpgsql as $$
declare
  actual text;
  first_pid integer;
  second_pid integer;
  deadline timestamptz;
begin
  perform dblink_connect('first', 'dbname=postgres');
  perform dblink_connect('second', 'dbname=postgres');
  select pid into first_pid from dblink('first','select pg_backend_pid()') as t(pid integer);
  select pid into second_pid from dblink('second','select pg_backend_pid()') as t(pid integer);
  if operator_first then
    perform dblink_exec('first', 'set role service_role; set request.jwt.claim.role = ''service_role''');
  else
    perform dblink_exec('first', 'set role authenticated; set request.jwt.claim.sub = ''00000000-0000-0000-0000-000000000001''');
  end if;
  perform dblink_exec('second', 'set role authenticated; set request.jwt.claim.sub = ''00000000-0000-0000-0000-000000000001''');
  perform dblink_exec('first', 'begin');
  select code into actual from dblink('first', format('select public.test_write(%L)', first_sql)) as t(code text);
  if actual is distinct from '00000' then raise exception 'first write failed: % (%)', first_sql, actual; end if;
  perform dblink_send_query('second', format('select public.test_write(%L)', second_sql));
  deadline := clock_timestamp() + interval '8 seconds';
  loop
    exit when first_pid = any(pg_blocking_pids(second_pid));
    if independent_trips and dblink_is_busy('second') = 0 then exit; end if;
    if clock_timestamp() > deadline or dblink_is_busy('second') = 0 then
      raise exception 'second write did not wait for first: %', second_sql;
    end if;
    perform pg_sleep(0.02);
  end loop;
  perform dblink_exec('first', 'commit');
  select code into actual from dblink_get_result('second') as t(code text);
  if actual is distinct from expected then raise exception 'second write: %, expected %, got %', second_sql, expected, actual; end if;
  perform dblink_disconnect('first');
  perform dblink_disconnect('second');
end $$;

-- Two trips already exist. The recovered user can take precisely the last free slot.
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
select create_trip('A') as a, create_trip('B') as b \gset
reset role;
call test_race('select create_trip(''C'')', 'select create_trip(''D'')', 'P0001');
call test_race(format('select add_trip_date(%L, ''2026-12-01'', 1)', :'a'),
               format('select add_trip_place(%L, ''Cafe'', 1)', :'a'), '40001');
call test_race(format('select add_trip_place(%L, ''Park'', 2)', :'a'),
               format('select add_trip_place(%L, ''Museum'', 1)', :'b'), '00000', independent_trips => true);

-- A concurrent creator observes the committed policy change and then the downgrade.
call test_race('select operator_set_tier_limits(''free'', 4, 50, 1)', 'select create_trip(''D'')', '00000', true);
set role service_role;
set request.jwt.claim.role = 'service_role';
select operator_set_user_access('00000000-0000-0000-0000-000000000001','paid1',false);
reset role;
call test_race('select operator_set_user_access(''00000000-0000-0000-0000-000000000001'',''free'',false)',
               'select create_trip(''E'')', 'P0001', true);

do $$
begin
  if (select count(*) from trips) <> 4 or (select count(*) from trip_dates) <> 1
    or (select count(*) from places) <> 2
    or not exists (select from trips where name='A' and revision=3)
    or not exists (select from trips where name='B' and revision=2)
    or not exists (select from places p join trips t on t.id=p.trip_id where t.name='A' and p.name='Park')
    or not exists (select from places p join trips t on t.id=p.trip_id where t.name='B' and p.name='Museum')
    or (select revision from app_settings) <> 2 then
    raise exception 'unexpected persisted trips, dates, places or revisions';
  end if;
end $$;

-- Exercise each tier through the real RPCs as a synthetic authenticated user.
set role service_role;
select operator_set_tier_limits('free', 3, 50, 2);
reset role;
insert into auth.users(id) values
  ('00000000-0000-0000-0000-000000000003'),
  ('00000000-0000-0000-0000-000000000004'),
  ('00000000-0000-0000-0000-000000000005');
set role service_role;
select operator_set_user_access('00000000-0000-0000-0000-000000000004', 'paid1', false);
select operator_set_user_access('00000000-0000-0000-0000-000000000005', 'paid2', false);
reset role;
set role authenticated;
do $$
declare
  sample record;
  first_trip uuid;
  result text;
begin
  for sample in select * from (values
    ('00000000-0000-0000-0000-000000000003', 3, 50),
    ('00000000-0000-0000-0000-000000000004', 15, 150),
    ('00000000-0000-0000-0000-000000000005', 50, 300)
  ) as cases(user_id, trips_allowed, places_allowed) loop
    perform set_config('request.jwt.claim.sub', sample.user_id, false);
    first_trip := create_trip('First trip');
    for i in 2..sample.trips_allowed loop perform create_trip('Trip ' || i); end loop;
    if test_write('select create_trip(''Extra'')') <> 'P0001' then raise exception 'trip boundary: %', sample; end if;
    for i in 1..sample.places_allowed loop perform add_trip_place(first_trip, 'Place ' || i, i); end loop;
    result := test_write(format('select add_trip_place(%L, ''Extra'', %s)', first_trip, sample.places_allowed + 1));
    if result <> 'P0001' then raise exception 'place boundary: %, got %', sample, result; end if;
  end loop;
end $$;
reset role;

-- The last account now exceeds both free limits. Existing dates stay editable.
set role service_role;
select operator_set_user_access('00000000-0000-0000-0000-000000000005', 'free', false);
reset role;
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-000000000005';
do $$
declare
  first_trip uuid := (select id from trips where name='First trip');
begin
  perform add_trip_date(first_trip, '2026-12-01', 301);
  if test_write(format('select add_trip_date(%L, ''2026-12-01'', 302)', first_trip)) <> '23505'
    or test_write('select create_trip(''After downgrade'')') <> 'P0001'
    or test_write(format('select add_trip_place(%L, ''Extra'', 302)', first_trip)) <> 'P0001'
    or (select count(*) from trips) <> 50 or (select count(*) from places) <> 300
    or (select count(*) from trip_dates) <> 1 or (select revision from trips where id=first_trip) <> 302 then
    raise exception 'downgrade or duplicate date changed saved data';
  end if;
end $$;
