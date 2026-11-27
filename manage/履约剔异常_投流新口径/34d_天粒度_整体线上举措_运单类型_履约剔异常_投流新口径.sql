/* 天粒度：整体 / 线上 / 线下 / 各举措 × 运单类型（合计+撮合/TMS/网货）
 * 最新口径：履约剔异常 + 投流新口径 + 多举措等权分摊
 * 对齐：
 *   - 结构同 manage/34_天粒度_整体线上举措_运单类型.sql
 *   - 履约/异常/微信过滤/投流企业池同 01d_月度汇总_履约剔异常_投流新口径.sql
 * 履约日 = DATE(unload_time)；排除 异常剔除+申诉中
 * 投流新：投放业务表 emp/psn/co 链路 ∪ 拼表单 ∪ 卓易通(zyt≥2026-09-01) → 货主企业
 * 输出：日期 | 统计层 | 维度 | 运单类型 | 运单量
 * 改日期：调 tim.range_start / as_of_dt
 */
WITH tim AS (
    SELECT
        DATE '2026-10-01' AS range_start,
        DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY) AS as_of_dt   /* 统计截止日，右闭 */
),
/* ===== 异常运单判定（履约新口径） ===== */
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
/* ===== 举措归属（投流=新口径） ===== */
company_zm AS (
    SELECT DISTINCT invitee_id
    FROM dwd_vlsp_mt_user_recruitment_business_process_minf zm
    LEFT JOIN dwd_vlsp_mt_em_user_manage_info_minf t1
        ON zm.invitee_company_user_id = t1.psn_acct_user_base_id
        AND t1.is_fake_user = '0'
    WHERE activity_title = '货主招募活动'
      AND invitee_id IS NOT NULL AND invitee_id <> ''
),
company_tl AS (
    SELECT DISTINCT comp.company_id
    FROM (
        SELECT
            a.user_id,
            a.psn_user_id,
            a.emp_user_id,
            a.co_id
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
    SELECT customer_company_id, MAX(sales_lv1_company_id) AS sales_lv1_company_id
    FROM dwd_vlsp_mt_bt_sale_cluer_record_business_process_minf
    WHERE biz_segment_code = 2001 AND prod_line_code IN (3002) AND status <> 13
      AND customer_company_id IS NOT NULL
    GROUP BY customer_company_id
),
waybill_hit AS (
    SELECT
        waybill.waybill_id,
        DATE(waybill.unload_time) AS dt,
        CASE
            WHEN waybill.invoice_type = 20 THEN '网货'
            WHEN waybill.invoice_type = 10 AND waybill.tms_flag = 10 THEN 'TMS'
            ELSE '撮合'
        END AS waybill_type,
        CASE WHEN company_wxx.sales_lv1_company_id IS NOT NULL THEN 1 ELSE 0 END AS hit_offline,
        CASE WHEN company_zm.invitee_id IS NOT NULL THEN 1 ELSE 0 END AS hit_zm,
        CASE WHEN company_tl.company_id IS NOT NULL THEN 1 ELSE 0 END AS hit_tl,
        CASE WHEN company_dx.company_name_dx IS NOT NULL THEN 1 ELSE 0 END AS hit_dx,
        CASE WHEN company_dd.company_name_dd IS NOT NULL THEN 1 ELSE 0 END AS hit_dd,
        CASE
            WHEN company_wxx.sales_lv1_company_id IS NULL
             AND company_zm.invitee_id IS NULL AND company_tl.company_id IS NULL
             AND company_dx.company_name_dx IS NULL AND company_dd.company_name_dd IS NULL
            THEN 1 ELSE 0
        END AS hit_wxx
    FROM dwd.dwd_vlsp_mt_match_waybill_match_business_process_minf waybill
    CROSS JOIN tim t
    LEFT JOIN company_zm  ON company_zm.invitee_id = waybill.process_shipper_company_id
    LEFT JOIN company_tl  ON company_tl.company_id = waybill.process_shipper_company_id
    LEFT JOIN company_dx  ON company_dx.company_name_dx = waybill.process_shipper_company_name
    LEFT JOIN company_dd  ON company_dd.company_name_dd = waybill.process_shipper_company_name
    LEFT JOIN company_wxx ON company_wxx.customer_company_id = waybill.process_shipper_company_id
    WHERE DATE(waybill.unload_time) BETWEEN t.range_start AND t.as_of_dt
      AND waybill.load_time IS NOT NULL
      AND waybill.unload_time IS NOT NULL
      AND (
          company_wxx.sales_lv1_company_id IS NOT NULL
          OR NVL(waybill.shipper_company_name, '') NOT IN (
              SELECT DISTINCT dept_name
              FROM dim.dim_vlsp_weixin_biz_company_minf
          )
      )
      AND waybill.waybill_status NOT IN (540, 100)
      AND NVL(waybill.shipper_company_id, '') NOT IN (
          '065d39e9afac48d8a0bdc5896c18d96c', 1993982792389951488,
          1993985265305452544, 1994003031330062336
      )
      AND (waybill.tms_flag = 20 OR (waybill.tms_flag = 10 AND waybill.driver_operate_accept_time IS NOT NULL))
),
waybill_split AS (
    SELECT
        wh.waybill_id, wh.dt, wh.waybill_type,
        wh.hit_offline, wh.hit_zm, wh.hit_tl, wh.hit_dx, wh.hit_dd, wh.hit_wxx,
        CASE WHEN wh.hit_zm  = 1 THEN 1.0 / NULLIF(wh.hit_zm + wh.hit_tl + wh.hit_dx + wh.hit_dd + wh.hit_wxx, 0) ELSE 0 END AS w_zm,
        CASE WHEN wh.hit_tl  = 1 THEN 1.0 / NULLIF(wh.hit_zm + wh.hit_tl + wh.hit_dx + wh.hit_dd + wh.hit_wxx, 0) ELSE 0 END AS w_tl,
        CASE WHEN wh.hit_dx  = 1 THEN 1.0 / NULLIF(wh.hit_zm + wh.hit_tl + wh.hit_dx + wh.hit_dd + wh.hit_wxx, 0) ELSE 0 END AS w_dx,
        CASE WHEN wh.hit_dd  = 1 THEN 1.0 / NULLIF(wh.hit_zm + wh.hit_tl + wh.hit_dx + wh.hit_dd + wh.hit_wxx, 0) ELSE 0 END AS w_dd,
        CASE WHEN wh.hit_wxx = 1 THEN 1.0 / NULLIF(wh.hit_zm + wh.hit_tl + wh.hit_dx + wh.hit_dd + wh.hit_wxx, 0) ELSE 0 END AS w_wxx
    FROM waybill_hit wh
    LEFT JOIN abnormal_waybill abn ON abn.waybill_id = wh.waybill_id
    WHERE abn.waybill_id IS NULL
),
/* 按日 × 运单类型 */
agg_type AS (
    SELECT
        dt,
        waybill_type,
        COUNT(DISTINCT waybill_id) AS total_cnt,
        COUNT(DISTINCT CASE WHEN hit_offline = 1 THEN waybill_id END) AS offline_cnt,
        COUNT(DISTINCT CASE WHEN hit_zm + hit_tl + hit_dx + hit_dd + hit_wxx > 0 THEN waybill_id END) AS online_cnt,
        SUM(w_zm)  AS zm_cnt,
        SUM(w_tl)  AS tl_cnt,
        SUM(w_dx)  AS dx_cnt,
        SUM(w_dd)  AS dd_cnt,
        SUM(w_wxx) AS wxx_cnt
    FROM waybill_split
    GROUP BY dt, waybill_type
),
/* 按日合计 */
agg_day AS (
    SELECT
        dt,
        SUM(total_cnt)   AS total_cnt,
        SUM(offline_cnt) AS offline_cnt,
        SUM(online_cnt)  AS online_cnt,
        SUM(zm_cnt)      AS zm_cnt,
        SUM(tl_cnt)      AS tl_cnt,
        SUM(dx_cnt)      AS dx_cnt,
        SUM(dd_cnt)      AS dd_cnt,
        SUM(wxx_cnt)     AS wxx_cnt
    FROM agg_type
    GROUP BY dt
),
result AS (
    SELECT dt, '整体' AS 统计层, '整体' AS 维度, '合计' AS 运单类型, total_cnt AS 运单量 FROM agg_day
    UNION ALL
    SELECT dt, '整体', '整体', waybill_type, total_cnt FROM agg_type

    UNION ALL
    SELECT dt, '线上', '线上', '合计', online_cnt FROM agg_day
    UNION ALL
    SELECT dt, '线上', '线上', waybill_type, online_cnt FROM agg_type

    UNION ALL
    SELECT dt, '线下', '线下', '合计', offline_cnt FROM agg_day
    UNION ALL
    SELECT dt, '线下', '线下', waybill_type, offline_cnt FROM agg_type

    UNION ALL
    SELECT dt, '举措', '货主招募', '合计', zm_cnt  FROM agg_day
    UNION ALL
    SELECT dt, '举措', '投流',     '合计', tl_cnt  FROM agg_day
    UNION ALL
    SELECT dt, '举措', '电销',     '合计', dx_cnt  FROM agg_day
    UNION ALL
    SELECT dt, '举措', '调度',     '合计', dd_cnt  FROM agg_day
    UNION ALL
    SELECT dt, '举措', '无线下销售归属', '合计', wxx_cnt FROM agg_day

    UNION ALL
    SELECT dt, '举措', '货主招募', waybill_type, zm_cnt  FROM agg_type
    UNION ALL
    SELECT dt, '举措', '投流',     waybill_type, tl_cnt  FROM agg_type
    UNION ALL
    SELECT dt, '举措', '电销',     waybill_type, dx_cnt  FROM agg_type
    UNION ALL
    SELECT dt, '举措', '调度',     waybill_type, dd_cnt  FROM agg_type
    UNION ALL
    SELECT dt, '举措', '无线下销售归属', waybill_type, wxx_cnt FROM agg_type
)
SELECT
    dt AS 日期,
    统计层,
    维度,
    运单类型,
    ROUND(运单量, 2) AS 运单量
FROM result
ORDER BY
    日期,
    CASE 统计层
        WHEN '整体' THEN 1
        WHEN '线上' THEN 2
        WHEN '线下' THEN 3
        WHEN '举措' THEN 4
        ELSE 9
    END,
    CASE 维度
        WHEN '整体' THEN 0
        WHEN '线上' THEN 1
        WHEN '线下' THEN 2
        WHEN '货主招募' THEN 10
        WHEN '投流' THEN 11
        WHEN '电销' THEN 12
        WHEN '调度' THEN 13
        WHEN '无线下销售归属' THEN 14
        ELSE 99
    END,
    CASE 运单类型
        WHEN '合计' THEN 0
        WHEN '撮合' THEN 1
        WHEN 'TMS' THEN 2
        WHEN '网货' THEN 3
        ELSE 9
    END;
