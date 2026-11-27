/* 月度 · 分举措 × 新老 · 成交货主数 / 成交运单量 / 单货主运单量
 * 口径：履约剔异常 + 投流新口径 + 四举措等权均分
 *
 * 新老：按「事件所在月」月初判 — first_dt >= 该月月初 → 新货主
 * 运单：unload_time 落在各月 [月初, 月末或 as_of]；等权分摊 weight=1/命中举措数
 * 单货主运单量 = 成交运单量 / 成交货主数
 *
 * 改日期：改 tim0.range_start / as_of_dt（会按月展开，如 8/1～11/3 → 8/9/10/11 四周）
 */
WITH tim0 AS (
    SELECT
        DATE '2026-08-01' AS range_start,
        DATE '2026-11-03' AS as_of_dt
),
tim AS (
    SELECT range_start, as_of_dt
    FROM tim0
),
month_spine AS (
    SELECT
        DATE_FORMAT(DATE_ADD(t.range_start, INTERVAL n.n MONTH), '%Y-%m-01') AS mon
    FROM tim t
    JOIN (
        SELECT 0 AS n UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3
        UNION ALL SELECT 4 UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7
        UNION ALL SELECT 8 UNION ALL SELECT 9 UNION ALL SELECT 10 UNION ALL SELECT 11
    ) n
        ON DATE_ADD(t.range_start, INTERVAL n.n MONTH)
           <= DATE_FORMAT(t.as_of_dt, '%Y-%m-01')
),
month_meta AS (
    SELECT
        m.mon,
        CASE
            WHEN m.mon = DATE_FORMAT(t.as_of_dt, '%Y-%m-01') THEN t.as_of_dt
            ELSE LAST_DAY(m.mon)
        END AS mon_end,
        t.as_of_dt
    FROM month_spine m
    CROSS JOIN tim t
),
/* ===== 异常运单判定 ===== */
ab_raw AS (
    SELECT
        ab.waybill_id,
        CASE
            WHEN scenario_tags LIKE '%账号登录异常-剔除%'
              OR scenario_tags LIKE '%同时段履约多单-剔除%'
              OR scenario_tags LIKE '%装卸货打卡异常-剔除%'
              OR scenario_tags LIKE '%司机近30天行程异常-剔除%'
            THEN '剔除'
            ELSE '下发'
        END AS 类别
    FROM ads.ads_vlsp_mt_match_waybill_abnormal_detail_info_df ab
    WHERE (
        scenario_tags LIKE '%运费异常%'
        OR scenario_tags LIKE '%秒装秒卸%'
        OR scenario_tags LIKE '%时速异常高%'
        OR scenario_tags LIKE '%装卸货打卡异常-申诉%'
        OR scenario_tags LIKE '%装卸货打卡异常-剔除%'
        OR scenario_tags LIKE '%司机近30天行程异常%'
        OR scenario_tags LIKE '%账号登录异常%'
        OR scenario_tags LIKE '%同时段履约多单-剔除%'
        OR scenario_tags LIKE '%运单间隔过短%'
    )
),
ab AS (
    SELECT
        waybill_id,
        CASE WHEN MAX(CASE WHEN 类别 = '剔除' THEN 1 ELSE 0 END) = 1 THEN '剔除' ELSE '下发' END AS 类别
    FROM ab_raw
    GROUP BY waybill_id
),
ss_raw AS (
    SELECT DISTINCT waybill_id, '申诉成功' AS 是否申诉成功
    FROM match_way_abnormal_appeal_approved_info
    WHERE waybill_id NOT IN (SELECT DISTINCT waybill_id FROM match_way_abnormal_appeal_failed_info)
    UNION ALL
    SELECT DISTINCT waybill_id, '申诉失败' AS 是否申诉成功
    FROM match_way_abnormal_appeal_failed_info
    UNION ALL
    SELECT DISTINCT
        waybill_id,
        CASE
            WHEN appl_status IN (100, 300, 310, 410, 500) THEN '申诉中'
            WHEN appl_status IN (400) THEN '申诉成功'
            WHEN appl_status IN (110, 200, 320, 440) THEN '申诉失败'
            ELSE CAST(appl_status AS STRING)
        END AS 是否申诉成功
    FROM ads.ads_vlsp_mt_match_waybill_high_abnormal_detail_info_minf
),
ss AS (
    SELECT
        waybill_id,
        CASE
            WHEN MAX(CASE WHEN 是否申诉成功 = '申诉成功' THEN 1 ELSE 0 END) = 1 THEN '申诉成功'
            WHEN MAX(CASE WHEN 是否申诉成功 = '申诉中' THEN 1 ELSE 0 END) = 1 THEN '申诉中'
            WHEN MAX(CASE WHEN 是否申诉成功 = '申诉失败' THEN 1 ELSE 0 END) = 1 THEN '申诉失败'
            ELSE NULL
        END AS 是否申诉成功
    FROM ss_raw
    GROUP BY waybill_id
),
type_ab AS (
    SELECT
        ab.waybill_id,
        CASE
            WHEN ab.类别 = '剔除'
              OR (ab.类别 = '下发' AND ss.是否申诉成功 = '申诉失败')
            THEN '异常剔除'
            WHEN ab.类别 = '下发' AND (ss.waybill_id IS NULL OR ss.是否申诉成功 = '申诉中')
            THEN '申诉中'
            WHEN ab.类别 = '下发' AND ss.是否申诉成功 = '申诉成功'
            THEN '申诉成功'
            ELSE NULL
        END AS 异常类别
    FROM ab
    LEFT JOIN ss ON ab.waybill_id = ss.waybill_id
),
abnormal_waybill AS (
    SELECT DISTINCT waybill_id
    FROM type_ab
    WHERE 异常类别 IN ('异常剔除', '申诉中')
),
/* ===== 首活日 ===== */
tms_waybill AS (
    SELECT waybill_create_time, shipper_company_id, waybill_id
    FROM dwd_vlsp_mt_match_waybill_tms_business_process_minf
    WHERE COALESCE(shipper_company_id, '') NOT IN (
        '065d39e9afac48d8a0bdc5896c18d96c',
        '1993982792389951488',
        '1993985265305452544',
        '1994003031330062336'
    )
      AND tms_flag = 10
    GROUP BY 1, 2, 3
),
goods AS (
    SELECT create_dt, publish_company_id, goods_id
    FROM dwd_vlsp_mt_em_goods_manage_info_minf
    WHERE goods_status <> 10
      AND COALESCE(publish_company_id, '') NOT IN (
        '065d39e9afac48d8a0bdc5896c18d96c',
        '1993982792389951488',
        '1993985265305452544',
        '1994003031330062336'
    )
      AND goods_id NOT IN ('CHQY20251204000000016246', 'CHQY20251211000000012094')
    GROUP BY 1, 2, 3
),
base AS (
    SELECT DATE(waybill_create_time) AS create_dt, shipper_company_id AS company_id
    FROM tms_waybill
    UNION
    SELECT create_dt, publish_company_id AS company_id
    FROM goods
),
company_first AS (
    SELECT company_id, create_dt AS first_dt
    FROM (
        SELECT
            company_id,
            create_dt,
            ROW_NUMBER() OVER (PARTITION BY company_id ORDER BY create_dt) AS rn
        FROM base
    ) t
    WHERE rn = 1
),
/* ===== 举措池（投流新口径） ===== */
company_zm AS (
    SELECT DISTINCT invitee_id AS company_id
    FROM dwd_vlsp_mt_user_recruitment_business_process_minf
    WHERE activity_title = '货主招募活动'
      AND invitee_id IS NOT NULL
      AND invitee_id <> ''
),
company_tl AS (
    SELECT DISTINCT comp.company_id
    FROM (
        SELECT a.user_id, a.psn_user_id, a.emp_user_id, a.co_id
        FROM dwd_vlsp_mt_bt_advertise_placement_business_process_minf a
        WHERE a.user_id <> ''
        UNION ALL
        SELECT
            b.user_base_id AS user_id,
            CAST(NULL AS STRING) AS psn_user_id,
            CAST(NULL AS STRING) AS emp_user_id,
            CAST(NULL AS STRING) AS co_id
        FROM match_shipper_table_advertise_info a
        LEFT JOIN dwd_vlsp_mt_em_user_manage_info_minf b
            ON a.telephone = b.telephone
        WHERE b.user_base_id <> ''
        UNION ALL
        SELECT
            user_base_id AS user_id,
            CAST(NULL AS STRING) AS psn_user_id,
            CAST(NULL AS STRING) AS emp_user_id,
            CAST(NULL AS STRING) AS co_id
        FROM dwd_vlsp_mt_tracking_event_unique_device_mi
        WHERE event_type IN ('hc_release_enter')
          AND client_type IN ('app')
          AND role_type IN ('50', '货主')
          AND app_channel IN ('zyt')
          AND event_time >= '2026-09-01 00:00:00'
          AND user_base_id IS NOT NULL
          AND user_base_id <> ''
        GROUP BY user_base_id
    ) ad
    LEFT JOIN dwd_vlsp_mt_em_user_manage_info_minf t1
        ON COALESCE(ad.emp_user_id, ad.user_id) = t1.user_base_id
    LEFT JOIN dwd_vlsp_mt_em_user_manage_info_minf t2
        ON t1.psn_acct_user_base_id = t2.user_base_id
    LEFT JOIN dwd_vlsp_mt_em_user_manage_info_minf t3
        ON t3.psn_acct_user_base_id = COALESCE(ad.psn_user_id, ad.user_id)
    LEFT JOIN (
        SELECT company_id
        FROM dwd_vlsp_mt_em_company_manage_info_minf
        WHERE is_fake_company_apply_user = '0'
    ) comp
        ON COALESCE(ad.co_id, t1.company_id, t3.company_id) = comp.company_id
    WHERE (t1.is_shipper = 1 OR t2.is_shipper = 1)
      AND t1.is_fake_user = '0'
      AND comp.company_id IS NOT NULL
),
company_dx AS (
    SELECT DISTINCT company_name AS company_name_dx
    FROM match_shipper_telesales_leads_info
),
company_dd AS (
    SELECT DISTINCT company_name AS company_name_dd
    FROM match_shipper_dispatching_leads_info
),
/* ===== 区间履约运单 + 举措命中（新老在归月时按事件月月初判） ===== */
waybill_hit AS (
    SELECT
        waybill.waybill_id,
        waybill.shipper_company_id,
        DATE(waybill.unload_time) AS event_dt,
        cf.first_dt,
        CASE WHEN zm.company_id IS NOT NULL THEN 1 ELSE 0 END AS hit_zm,
        CASE WHEN tl.company_id IS NOT NULL THEN 1 ELSE 0 END AS hit_tl,
        CASE WHEN dx.company_name_dx IS NOT NULL THEN 1 ELSE 0 END AS hit_dx,
        CASE WHEN dd.company_name_dd IS NOT NULL THEN 1 ELSE 0 END AS hit_dd
    FROM dwd.dwd_vlsp_mt_match_waybill_match_business_process_minf waybill
    LEFT JOIN company_zm zm
        ON zm.company_id = waybill.process_shipper_company_id
    LEFT JOIN company_tl tl
        ON tl.company_id = waybill.process_shipper_company_id
    LEFT JOIN company_dx dx
        ON dx.company_name_dx = waybill.process_shipper_company_name
    LEFT JOIN company_dd dd
        ON dd.company_name_dd = waybill.process_shipper_company_name
    LEFT JOIN company_first cf
        ON cf.company_id = waybill.shipper_company_id
    CROSS JOIN tim t
    WHERE DATE(waybill.unload_time) >= t.range_start
      AND DATE(waybill.unload_time) <= t.as_of_dt
      AND waybill.load_time IS NOT NULL
      AND waybill.unload_time IS NOT NULL
      AND waybill.waybill_status NOT IN (540, 100)
      AND NVL(waybill.shipper_company_id, '') NOT IN (
          '065d39e9afac48d8a0bdc5896c18d96c',
          1993982792389951488,
          1993985265305452544,
          1994003031330062336
      )
      AND (
          waybill.tms_flag = 20
          OR (waybill.tms_flag = 10 AND waybill.driver_operate_accept_time IS NOT NULL)
      )
      AND cf.first_dt IS NOT NULL
),
waybill_split AS (
    SELECT
        wh.*,
        wh.hit_zm + wh.hit_tl + wh.hit_dx + wh.hit_dd AS hit_cnt
    FROM waybill_hit wh
    LEFT JOIN abnormal_waybill abn ON abn.waybill_id = wh.waybill_id
    WHERE abn.waybill_id IS NULL
),
waybill_initiative AS (
    SELECT event_dt, first_dt, shipper_company_id, waybill_id, '货主招募' AS initiative,
           CASE WHEN hit_zm = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END AS weight
    FROM waybill_split WHERE hit_cnt > 0
    UNION ALL
    SELECT event_dt, first_dt, shipper_company_id, waybill_id, '投流',
           CASE WHEN hit_tl = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END
    FROM waybill_split WHERE hit_cnt > 0
    UNION ALL
    SELECT event_dt, first_dt, shipper_company_id, waybill_id, '电销',
           CASE WHEN hit_dx = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END
    FROM waybill_split WHERE hit_cnt > 0
    UNION ALL
    SELECT event_dt, first_dt, shipper_company_id, waybill_id, '调度',
           CASE WHEN hit_dd = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END
    FROM waybill_split WHERE hit_cnt > 0
)
SELECT
    mm.mon AS 月份,
    mm.mon_end AS 截止日,
    f.initiative AS 举措,
    CASE
        WHEN f.first_dt >= mm.mon THEN '新货主'
        ELSE '老货主'
    END AS 新老货主,
    COUNT(DISTINCT f.shipper_company_id) AS 成交货主数,
    ROUND(SUM(f.weight), 4) AS 成交运单量,
    ROUND(
        SUM(f.weight) / NULLIF(COUNT(DISTINCT f.shipper_company_id), 0),
        2
    ) AS 单货主运单量
FROM waybill_initiative f
INNER JOIN month_meta mm
    ON f.event_dt >= mm.mon
   AND f.event_dt <= mm.mon_end
WHERE f.weight > 0
GROUP BY
    mm.mon,
    mm.mon_end,
    f.initiative,
    CASE
        WHEN f.first_dt >= mm.mon THEN '新货主'
        ELSE '老货主'
    END
ORDER BY
    月份,
    CASE 举措
        WHEN '货主招募' THEN 1 WHEN '投流' THEN 2
        WHEN '电销' THEN 3 WHEN '调度' THEN 4 ELSE 99
    END,
    CASE 新老货主 WHEN '新货主' THEN 1 WHEN '老货主' THEN 2 ELSE 99 END;
