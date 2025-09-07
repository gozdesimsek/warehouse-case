SELECT postgis_full_version();

create extension pgrouting;

--yol sınıflandırması kontrol edildi
select distinct fclass
from bursa_roads_osm;

--yol sınıflarına maxspeed değeri atandı
update bursa_roads_osm
set maxspeed = case fclass
    when 'motorway' then 120
    when 'motorway_link' then 100
    when 'trunk' then 110
    when 'trunk_link' then 90
    when 'primary' then 90
    when 'primary_link' then 70
    when 'secondary' then 70
    when 'secondary_link' then 50
    when 'tertiary' then 50
    when 'tertiary_link' then 40
    when 'residential' then 30
    when 'living_street' then 20
    when 'unclassified' then 40
    when 'service' then 30
    when 'track' then 20
    when 'track_grade1' then 20
    when 'track_grade2' then 15
    when 'track_grade3' then 10
    when 'track_grade4' then 5
    when 'track_grade5' then 5
    when 'pedestrian' then 5
    when 'footway' then 5
    when 'cycleway' then 15
    when 'path' then 5
    when 'steps' then 3
    when 'bridleway' then 5
    when 'busway' then 40
    else 30
end;

--her bir road parçası için max hıza göre süre belirlendi ve topology tanımlandı
alter table bursa_roads_osm
add column source integer,
add column target integer,
add column cost_time_sec numeric;

update bursa_roads_osm
set cost_time_sec = (st_length(geom::geography) / 1000.0) / maxspeed * 3600;

select pgr_createTopology('bursa_roads_osm', 0.001, 'geom', 'id');

---servis alanını oluşturma (burada 5 dakika en iyi sonucu verdi ama Google maps ile kıyaslandığında aslında 10-15 dakikalık servis alanı oluşturulmuş oldu)
create table service_areas_final2 as
select
    w.id as warehouse_id,
    st_buffer(st_union(br.geom), 0.001) as service_area_geom
from
    warehouse as w,
    pgr_drivingDistance(
        'select id, source, target, cost_time_sec as cost from bursa_roads_osm',
        (
            select node.id
            from bursa_roads_osm_vertices_pgr as node
            order by st_distance(node.the_geom, st_setsrid(st_makepoint(w.longitude, w.latitude), 4326)::geography)
            limit 1
        ),
        300,
        false
    ) as dr,
    bursa_roads_osm as br
where
    dr.edge = br.id
group by
    w.id;


--Final warehouse bilgisini  doldurma 

alter table siparis
add column final_warehouse_id integer;


--sipariş sadece 1 servis alanı ile kesişiyorsa o deponun idsi yazdırıldı, 2 ve daha fazla servis alanına denk geliyorsa da mesafeye göre en yakın sipariş yoğunluğuna göre en az yoğun depoya yönlendirmesi için depolar belirlendi

update siparis as s
set final_warehouse_id = (
    select
        case
            when count(sa.warehouse_id) = 1 then max(sa.warehouse_id)
            when count(sa.warehouse_id) > 1 then (
                select
                    ad.warehouse_id
                from (
                    select
                        sa2.warehouse_id,
                        st_distance(
                            st_setsrid(st_makepoint(s.longitude, s.latitude), 4326)::geography,
                            st_setsrid(st_makepoint(w.longitude, w.latitude), 4326)::geography
                        ) as mesafe
                    from
                        service_areas_final as sa2
                    join
                        warehouse as w on sa2.warehouse_id = w.id
                    where
                        st_within(st_setsrid(st_makepoint(s.longitude, s.latitude), 4326), sa2.service_area_geom)
                ) as ad
                left join (
                    select
                        final_warehouse_id,
                        count(*) as siparis_sayisi
                    from
                        siparis
                    where
                        final_warehouse_id is not null
                    group by
                        final_warehouse_id
                ) as dss on ad.warehouse_id = dss.final_warehouse_id
                order by
                    ad.mesafe asc,
                    coalesce(dss.siparis_sayisi, 0) asc
                limit 1
            )
        end
    from
        service_areas_final as sa
    where
        st_within(st_setsrid(st_makepoint(s.longitude, s.latitude), 4326), sa.service_area_geom)
    group by
        s.order_id
);
--null olanları en yakınındak siparişin deposu ile doldurma
update siparis as s_null
set final_warehouse_id = (
    select
        s_assigned.final_warehouse_id
    from
        siparis as s_assigned
    where
        s_assigned.final_warehouse_id is not null
    order by
        st_distance(
            st_setsrid(st_makepoint(s_null.longitude, s_null.latitude), 4326)::geography,
            st_setsrid(st_makepoint(s_assigned.longitude, s_assigned.latitude), 4326)::geography
        ) asc
    limit 1
)
where s_null.final_warehouse_id is null;

---KPI için depolara metrikleri hesaplatma ve bu metrikleri servis alanlarına yazdırma

ALTER TABLE warehouse
ADD COLUMN total_orders INTEGER,
ADD COLUMN avg_basket_value NUMERIC,
ADD COLUMN total_profit NUMERIC,
ADD COLUMN avg_delivery_duration_min NUMERIC,
ADD COLUMN avg_distance_meters NUMERIC;

ALTER TABLE siparis
ADD COLUMN delivery_time_min NUMERIC;

UPDATE siparis AS s
SET
    delivery_time_min = (
        st_distance(
            st_setsrid(st_makepoint(s.longitude, s.latitude), 4326)::geography,
            st_setsrid(st_makepoint(w.longitude, w.latitude), 4326)::geography
        ) * 1.3 -- Sapma faktörü
    ) / 333.33 -- Ortalama hız: dakikada ~333 metre (saatte 20 km)
FROM warehouse AS w
WHERE
    s.final_warehouse_id = w.id;

	
UPDATE warehouse AS w
SET
    total_orders = subquery.total_orders,
    avg_basket_value = subquery.avg_basket_value,
    total_profit = subquery.total_profit,
    avg_delivery_duration_original_min = subquery.avg_delivery_duration_original_min,
    avg_delivery_time_calculated_min = subquery.avg_delivery_time_calculated_min,
    avg_distance_meters = subquery.avg_distance_meters
FROM (
    SELECT
        s.final_warehouse_id,
        COUNT(s.order_id) AS total_orders,
        AVG(s.basket_value) AS avg_basket_value,
        SUM(s.profit) AS total_profit,
        AVG(s.delivery_duration) AS avg_delivery_duration_original_min,
        AVG(s.delivery_time_min) AS avg_delivery_time_calculated_min,
        AVG(ST_Distance(
            ST_SetSRID(ST_MakePoint(s.longitude, s.latitude), 4326)::geography,
            ST_SetSRID(ST_MakePoint(w2.longitude, w2.latitude), 4326)::geography
        )) AS avg_distance_meters
    FROM
        siparis AS s
    JOIN
        warehouse AS w2 ON s.final_warehouse_id = w2.id
    GROUP BY
        s.final_warehouse_id
) AS subquery
WHERE
    w.id = subquery.final_warehouse_id;

select * from warehouse;

