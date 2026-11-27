/* 11月调度新客：公司×日明细
 * 用来看三件事：头部公司是否把量拽起来、天粒度怎么走、和线下重了多少。
 *
 * 口径同 03g（履约剔异常 + 首活按卸货 + 投流新口径）：
 *   新货主 = 公司最早卸货日 first_dt 落在本月
 *   调度 = 公司名命中 match_shipper_dispatching_leads_info
 *   线下 = 销售线索 sales_lv1_company_id 非空（与 03g hit_offline 相同）
 *   整单 = 命中调度即计 1；均分 = 1 / 命中举措数，可对上 KPI 举措里的调度新货主
 *
 * 一行 = 一个公司一天。按公司整单从高到低排。
 * 改截止日：改 tim0.as_of_dt
 */
WITH tim0 AS (
    SELECT
        DATE '2026-11-01' AS mon_start,
        DATE '2026-11-16' AS as_of_dt
),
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
abnormal_waybill AS (
    SELECT DISTINCT waybill_id
    FROM (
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
    ) t
    WHERE 异常类别 IN ('异常剔除', '申诉中')
),
company_first AS (
    SELECT
        waybill.process_shipper_company_id AS company_id,
        MIN(DATE(waybill.unload_time)) AS first_dt
    FROM dwd.dwd_vlsp_mt_match_waybill_match_business_process_minf waybill
    LEFT JOIN abnormal_waybill abn
        ON abn.waybill_id = waybill.waybill_id
    WHERE waybill.unload_time IS NOT NULL
      AND waybill.load_time IS NOT NULL
      AND waybill.waybill_status NOT IN (540, 100)
      AND abn.waybill_id IS NULL
      AND NVL(waybill.process_shipper_company_id, '') NOT IN (
          '065d39e9afac48d8a0bdc5896c18d96c',
          1993982792389951488,
          1993985265305452544,
          1994003031330062336
      )
      AND (
          waybill.tms_flag = 20
          OR (waybill.tms_flag = 10 AND waybill.driver_operate_accept_time IS NOT NULL)
      )
    GROUP BY waybill.process_shipper_company_id
),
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
company_wxx AS (
    SELECT
        customer_company_id AS company_id,
        MAX(sales_lv1_company_id) AS sales_lv1_company_id
    FROM dwd_vlsp_mt_bt_sale_cluer_record_business_process_minf
    WHERE biz_segment_code = 2001
      AND prod_line_code IN (3002)
      AND status <> 13
      AND customer_company_id IS NOT NULL
    GROUP BY customer_company_id
),
waybill_hit AS (
    SELECT
        waybill.waybill_id,
        waybill.process_shipper_company_id AS company_id,
        waybill.process_shipper_company_name AS company_name,
        DATE(waybill.unload_time) AS event_dt,
        CASE
            WHEN waybill.invoice_type = 20 THEN '网货'
            WHEN waybill.invoice_type = 10 AND waybill.tms_flag = 10 THEN 'TMS'
            ELSE '撮合'
        END AS waybill_type,
        cf.first_dt,
        CASE WHEN wxx.sales_lv1_company_id IS NOT NULL THEN 1 ELSE 0 END AS hit_offline,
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
    LEFT JOIN company_wxx wxx
        ON wxx.company_id = waybill.process_shipper_company_id
    LEFT JOIN company_first cf
        ON cf.company_id = waybill.process_shipper_company_id
    LEFT JOIN abnormal_waybill abn
        ON abn.waybill_id = waybill.waybill_id
    CROSS JOIN tim0 t
    WHERE abn.waybill_id IS NULL
      AND DATE(waybill.unload_time) >= t.mon_start
      AND DATE(waybill.unload_time) <= t.as_of_dt
      AND cf.first_dt >= t.mon_start
      AND cf.first_dt <= t.as_of_dt
      AND dd.company_name_dd IS NOT NULL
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
),
day_company AS (
    SELECT
        event_dt,
        company_id,
        MAX(company_name) AS company_name,
        MAX(first_dt) AS first_dt,
        MAX(hit_offline) AS hit_offline,
        MAX(hit_zm) AS hit_zm,
        MAX(hit_tl) AS hit_tl,
        MAX(hit_dx) AS hit_dx,
        MAX(hit_zm + hit_tl + hit_dx + hit_dd) AS hit_cnt,
        COUNT(*) AS 整单,
        SUM(CASE WHEN waybill_type = 'TMS' THEN 1 ELSE 0 END) AS TMS整单,
        SUM(CASE WHEN waybill_type = '撮合' THEN 1 ELSE 0 END) AS 撮合整单,
        SUM(CASE WHEN waybill_type = '网货' THEN 1 ELSE 0 END) AS 网货整单
    FROM waybill_hit
    GROUP BY event_dt, company_id
),
company_tot AS (
    SELECT
        company_id,
        SUM(整单) AS 公司整单,
        SUM(整单 * 1.0 / NULLIF(hit_cnt, 0)) AS 公司均分,
        SUM(CASE WHEN hit_offline = 1 THEN 整单 ELSE 0 END) AS 公司线下重合整单
    FROM day_company
    GROUP BY company_id
),
company_rank AS (
    SELECT
        company_id,
        公司整单,
        公司均分,
        公司线下重合整单,
        ROW_NUMBER() OVER (ORDER BY 公司整单 DESC, company_id) AS 公司排名,
        公司整单 * 1.0 / SUM(公司整单) OVER () AS 公司占比,
        SUM(公司整单) OVER (ORDER BY 公司整单 DESC, company_id) * 1.0
            / SUM(公司整单) OVER () AS 累计占比
    FROM company_tot
)
SELECT
    d.event_dt AS 卸货日,
    d.company_id AS 公司ID,
    d.company_name AS 公司名称,
    d.first_dt AS 首活日,
    d.hit_offline AS 是否线下,
    CASE WHEN d.hit_cnt = 1 THEN 1 ELSE 0 END AS 是否仅调度,
    d.hit_cnt AS 命中举措数,
    d.整单,
    d.整单 * 1.0 / NULLIF(d.hit_cnt, 0) AS 均分,
    d.TMS整单,
    d.撮合整单,
    d.网货整单,
    r.公司整单,
    ROUND(r.公司均分, 2) AS 公司均分,
    r.公司线下重合整单,
    r.公司排名,
    ROUND(r.公司占比, 4) AS 公司占比,
    ROUND(r.累计占比, 4) AS 累计占比
FROM day_company d
JOIN company_rank r
    ON r.company_id = d.company_id
ORDER BY r.公司排名, d.event_dt
;
