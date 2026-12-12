-- ===== 千葉ラーメン冒険（ポイント・ランキング） =====
-- 冒険者は「ふっかつのじゅもん」（ひらがな16文字）でログインする。
-- じゅもんそのものは保存せず、ハッシュだけを保存する。

create table public.players (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(btrim(name)) between 1 and 12),
  town text not null check (char_length(town) between 1 and 20),
  token_hash text not null unique,
  created_at timestamptz not null default now()
);
create unique index players_name_key on public.players (lower(btrim(name)));
alter table public.players enable row level security;   -- ポリシーなし＝直接は読めない（関数経由のみ）

-- 地図にもともと載っている店の位置と特別クエストのボーナス
create table public.shop_meta (
  shop_id text primary key,
  name text not null,
  lat double precision not null,
  lng double precision not null,
  bonus int not null default 0
);
alter table public.shop_meta enable row level security;
create policy "anyone can read shop meta" on public.shop_meta for select to anon, authenticated using (true);
grant select on public.shop_meta to anon, authenticated;

insert into public.shop_meta (shop_id,name,lat,lng,bonus) values
 ('takeoka','竹岡式ラーメン',35.198,139.84,200),
 ('katsuura','勝浦タンタンメン',35.152,140.32,200),
 ('arirang','アリランラーメン',35.43,140.23,300),
 ('whitegau','ホワイトガウラーメン',35.425,139.975,0),
 ('funabashi','船橋ソースラーメン',35.701,139.985,0),
 ('tomita','濃厚豚骨魚介つけ麺',35.784,139.9,0),
 ('chibakara','ちばから（背脂ニンニク系）',35.512,140.088,0),
 ('naritake','背脂こってり系',35.693,140.02,0),
 ('shinsei','麺屋 真星',35.6706,139.8947,0),
 ('goemon','らーめん 五衛門 浦安店',35.6573,139.8953,0),
 ('mitake','ラーメン みたけ',35.5293,140.3126,300),
 ('nakataya','中田屋',35.695,139.98,0),
 ('komuro','支那ソバ 小むろ',35.68,139.92,0),
 ('johnny','らー麺屋 バリバリジョニー',35.678032,139.912537,0),
 ('hakase','博士ラーメン 別館',35.7648,139.9986,0),
 ('fukufuku','麺や 福々三座',35.72,140.09,0),
 ('sasamoto','鶏白湯らぁめん 笹本爲次郎商店',35.64,140.094,0),
 ('sugitaya','ラーメン 杉田家 千葉店',35.62,140.135,0),
 ('kokage','らーめん 木陰',35.668,140.22,0),
 ('torisuke','鶏すけ',35.722,140.268,0),
 ('fukunoji','らあめん 福のじ',35.4045,139.9734,0);

-- エリア倍率：北西部 ×1 ／ 中部 ×2 ／ 房総の南 ×3
create or replace function public.zone_mult(lat double precision, lng double precision)
returns int language sql immutable set search_path = '' as $$
  select case
    when lat < 35.36 or (lat < 35.47 and lng > 140.15) or (lat < 35.55 and lng > 140.25) then 3
    when lng < 140.16 and lat > 35.55 then 1
    else 2 end
$$;

-- 投稿・店にポイントと冒険者を記録する列
alter table public.shop_posts add column player_id uuid references public.players(id) on delete set null;
alter table public.shop_posts add column points int not null default 0;
alter table public.user_shops add column player_id uuid references public.players(id) on delete set null;
alter table public.user_shops add column points int not null default 0;
create index shop_posts_player_idx on public.shop_posts(player_id);
create index user_shops_player_idx on public.user_shops(player_id);

-- サイトから直接書き込まれた行は、冒険者なし・0ポイントに固定（ポイントは関数経由でのみ付く）
create or replace function public.force_no_points()
returns trigger language plpgsql set search_path = '' as $$
begin
  if current_user in ('anon','authenticated') then
    new.player_id := null; new.points := 0;
  end if;
  return new;
end $$;
create trigger shop_posts_force_no_points before insert or update on public.shop_posts
  for each row execute function public.force_no_points();
create trigger user_shops_force_no_points before insert or update on public.user_shops
  for each row execute function public.force_no_points();

-- じゅもん → 冒険者
create or replace function public.player_by_token(p_token text)
returns public.players language sql stable security definer set search_path = '' as $$
  select * from public.players
  where token_hash = encode(extensions.digest(regexp_replace(coalesce(p_token,''), '\s', '', 'g'), 'sha256'), 'hex')
$$;
revoke all on function public.player_by_token(text) from public, anon, authenticated;

-- 冒険者のポイント合計（取り下げられた投稿・店は数えない）
create or replace function public.player_points(p_id uuid)
returns int language sql stable security definer set search_path = '' as $$
  select coalesce((select sum(points) from public.shop_posts where player_id = p_id and status = 'approved'),0)
       + coalesce((select sum(points) from public.user_shops where player_id = p_id and status = 'approved'),0)
$$;
revoke all on function public.player_points(uuid) from public, anon, authenticated;

-- 冒険者登録：じゅもんを作って一度だけ返す
create or replace function public.register_player(p_name text, p_town text)
returns json language plpgsql volatile security definer set search_path = '' as $$
declare
  kana constant text := 'あいうえおかきくけこさしすせそたちつてとなにぬねのはひふへほまみむめもやゆよらりるれろわをがぎぐげござじずぜぞだでどばびぶべぼ';
  tok text := ''; i int; pid uuid;
begin
  p_name := btrim(coalesce(p_name,''));
  if char_length(p_name) < 1 or char_length(p_name) > 12 then raise exception 'NAME_LENGTH'; end if;
  if exists (select 1 from public.players where lower(btrim(name)) = lower(p_name)) then raise exception 'NAME_TAKEN'; end if;
  for i in 1..16 loop
    tok := tok || substr(kana, (get_byte(extensions.gen_random_bytes(1),0) % 64) + 1, 1);
  end loop;
  insert into public.players(name, town, token_hash)
    values (p_name, coalesce(nullif(btrim(p_town),''),'その他'), encode(extensions.digest(tok,'sha256'),'hex'))
    returning id into pid;
  return json_build_object('token', tok, 'name', p_name);
end $$;

-- 自分の冒険の書
create or replace function public.get_me(p_token text)
returns json language plpgsql stable security definer set search_path = '' as $$
declare p public.players;
begin
  select * into p from public.player_by_token(p_token);
  if p.id is null then return null; end if;
  return json_build_object(
    'name', p.name, 'town', p.town, 'points', public.player_points(p.id),
    'visits', coalesce((select json_agg(distinct shop_id) from public.shop_posts where player_id = p.id and status='approved' and photo_path is not null), '[]'::json),
    'posts', (select count(*) from public.shop_posts where player_id = p.id and status='approved'),
    'shops', (select count(*) from public.user_shops where player_id = p.id and status='approved'),
    'rank', (select count(*) + 1 from public.players q where public.player_points(q.id) > public.player_points(p.id)),
    'town_rank', (select count(*) + 1 from public.players q where q.town = p.town and public.player_points(q.id) > public.player_points(p.id))
  );
end $$;

-- 店の位置とボーナス
create or replace function public.shop_place(p_shop text, out lat double precision, out lng double precision, out bonus int)
language plpgsql stable security definer set search_path = '' as $$
begin
  if p_shop like 'u-%' then
    select s.lat, s.lng, 0 into lat, lng, bonus from public.user_shops s
      where s.id::text = substr(p_shop,3) and s.status = 'approved';
  else
    select m.lat, m.lng, m.bonus into lat, lng, bonus from public.shop_meta m where m.shop_id = p_shop;
  end if;
end $$;

-- 冒険者として投稿：ポイントを計算して記録（同じ店でポイントがもらえるのは1日1回）
create or replace function public.submit_post(p_token text, p_shop_id text, p_nickname text, p_comment text, p_photo_path text)
returns json language plpgsql volatile security definer set search_path = '' as $$
declare p public.players; pl record; pts int := 0; base int; mult int := 1; got_today boolean;
begin
  select * into p from public.player_by_token(p_token);
  if p.id is null then raise exception 'BAD_TOKEN'; end if;
  select * into pl from public.shop_place(p_shop_id);
  if pl.lat is null then raise exception 'NO_SHOP'; end if;
  mult := public.zone_mult(pl.lat, pl.lng);
  base := case when p_photo_path is not null then 30 else 10 end;
  select exists (select 1 from public.shop_posts where player_id = p.id and shop_id = p_shop_id and points > 0
                   and (created_at at time zone 'Asia/Tokyo')::date = (now() at time zone 'Asia/Tokyo')::date) into got_today;
  if not got_today then
    pts := base * mult + case when p_photo_path is not null then coalesce(pl.bonus,0) else 0 end;
  end if;
  insert into public.shop_posts(shop_id, nickname, comment, photo_path, status, player_id, points)
    values (p_shop_id, coalesce(nullif(btrim(p_nickname),''), p.name), p_comment, p_photo_path, 'approved', p.id, pts);
  return json_build_object('points', pts, 'base', base, 'mult', mult, 'bonus', case when p_photo_path is not null then coalesce(pl.bonus,0) else 0 end,
                           'already', got_today, 'total', public.player_points(p.id));
end $$;

-- 冒険者としてお店を追加：100pt × エリア倍率（ポイントがもらえるのは1日5軒まで）
create or replace function public.add_shop(p_token text, p_name text, p_address text, p_lat double precision, p_lng double precision,
                                           p_genre text, p_menu text, p_comment text, p_nickname text)
returns json language plpgsql volatile security definer set search_path = '' as $$
declare p public.players; mult int; pts int; today_count int; s public.user_shops;
begin
  select * into p from public.player_by_token(p_token);
  if p.id is null then raise exception 'BAD_TOKEN'; end if;
  mult := public.zone_mult(p_lat, p_lng);
  select count(*) into today_count from public.user_shops where player_id = p.id and points > 0
    and (created_at at time zone 'Asia/Tokyo')::date = (now() at time zone 'Asia/Tokyo')::date;
  pts := case when today_count < 5 then 100 * mult else 0 end;
  insert into public.user_shops(name, address, lat, lng, genre, menu, comment, nickname, status, player_id, points)
    values (p_name, p_address, p_lat, p_lng, nullif(p_genre,''), nullif(p_menu,''), nullif(p_comment,''),
            coalesce(nullif(btrim(p_nickname),''), p.name), 'approved', p.id, pts)
    returning * into s;
  return json_build_object('shop', json_build_object('id',s.id,'name',s.name,'address',s.address,'lat',s.lat,'lng',s.lng,'genre',s.genre,
                           'menu',s.menu,'comment',s.comment,'nickname',s.nickname,'created_at',s.created_at),
                           'points', pts, 'mult', mult, 'total', public.player_points(p.id));
end $$;

-- ランキング（街を指定するとその街だけ）
create or replace function public.get_ranking(p_town text default null, p_limit int default 30)
returns table(rank bigint, name text, town text, points int)
language sql stable security definer set search_path = '' as $$
  select rank() over (order by t.points desc), t.name, t.town, t.points
  from (select q.name, q.town, public.player_points(q.id) as points from public.players q
        where p_town is null or q.town = p_town) t
  where t.points > 0
  order by t.points desc, t.name
  limit least(greatest(coalesce(p_limit,30),1),100)
$$;

grant execute on function public.register_player(text,text), public.get_me(text),
  public.submit_post(text,text,text,text,text),
  public.add_shop(text,text,text,double precision,double precision,text,text,text,text),
  public.get_ranking(text,int), public.zone_mult(double precision,double precision)
  to anon, authenticated;
revoke all on function public.shop_place(text) from public, anon, authenticated;
