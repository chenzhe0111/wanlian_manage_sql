/* 举措 × 新老货主 × 运单类型 | 成交运单量 + 自闭环 | 周度 + 月度
 * 履约剔异常 | 投流新口径 | 四举措等权均分
 *
 * 自闭环（同 45 / 46c）= 线上且 hit_offline=0。
 *   运单量：等权分摊后只保留 hit_offline=0 的权重；线下行恒为 0
 *   占比：该行自闭环运单量 / 该行成交运单量，输出为百分数（2.18 = 2.18%）
 *
 * 基于 03f，砍掉注册/认证/发货等漏斗指标；只保留成交运单量，并拆运单类型：
 *   invoice_type=20 → 网货
 *   invoice_type=10 且 tms_flag=10 → TMS
 *   其余 → 撮合
 * 另出一行不拆类型：运单类型=合计，即举措 × 新老。占比用合计单量相除。
 *
 * 新老（同 03f 首活按卸货）：
 *   first_dt = 公司最早卸货日 MIN(unload_time)，公司键 = process_shipper_company_id
 *   月度：first_dt >= 事件所在月月初
 *   周度：first_dt >= 当周 week_start（周按周首次）
 *
 * 同期（同 03f）：
 *   月度：本月 1 日～截止日序 vs 上月 1 日～上月同日
 *   周度：本周（周三起始，截到 as_of）vs 上周同长度
 *
 * 改日期：改 tim0.range_start / as_of_dt
 */
WITH tim0 AS (
    SELECT
        DATE '2026-07-01' AS range_start,
        DATE '2026-11-02' AS as_of_dt
),
tim AS (
    SELECT
        range_start,
        as_of_dt,
        DATE_SUB(range_start, INTERVAL 1 MONTH) AS data_start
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
            WHEN m.mon = DATE_FORMAT(t.as_of_dt, '%Y-%m-01') THEN DAY(t.as_of_dt)
            ELSE DAY(LAST_DAY(m.mon))
        END AS cutoff_dom,
        DATE_SUB(m.mon, INTERVAL 1 MONTH) AS prev_mon,
        t.as_of_dt
    FROM month_spine m
    CROSS JOIN tim t
),
week_meta AS (
    SELECT DISTINCT
        ws.week_start,
        LEAST(DATE_ADD(ws.week_start, INTERVAL 6 DAY), t.as_of_dt) AS week_end,
        DATEDIFF(LEAST(DATE_ADD(ws.week_start, INTERVAL 6 DAY), t.as_of_dt), ws.week_start) AS span_days,
        DATE_SUB(ws.week_start, INTERVAL 7 DAY) AS prev_week_start
    FROM tim t
    CROSS JOIN (
        SELECT
            DATE_SUB(
                DATE_ADD(t2.data_start, INTERVAL s.n DAY),
                INTERVAL ((WEEKDAY(DATE_ADD(t2.data_start, INTERVAL s.n DAY)) - 2 + 7) % 7) DAY
            ) AS week_start
        FROM tim t2
        CROSS JOIN (
            SELECT 0 AS n UNION ALL SELECT 7 UNION ALL SELECT 14 UNION ALL SELECT 21
            UNION ALL SELECT 28 UNION ALL SELECT 35 UNION ALL SELECT 42 UNION ALL SELECT 49
            UNION ALL SELECT 56 UNION ALL SELECT 63 UNION ALL SELECT 70 UNION ALL SELECT 77
            UNION ALL SELECT 84 UNION ALL SELECT 91 UNION ALL SELECT 98 UNION ALL SELECT 105
            UNION ALL SELECT 112 UNION ALL SELECT 119 UNION ALL SELECT 126 UNION ALL SELECT 133
            UNION ALL SELECT 140 UNION ALL SELECT 147 UNION ALL SELECT 154 UNION ALL SELECT 161
            UNION ALL SELECT 168 UNION ALL SELECT 175 UNION ALL SELECT 182 UNION ALL SELECT 189
        ) s
        WHERE DATE_ADD(t2.data_start, INTERVAL s.n DAY) <= t2.as_of_dt
    ) ws
    WHERE ws.week_start <= t.as_of_dt
      AND LEAST(DATE_ADD(ws.week_start, INTERVAL 6 DAY), t.as_of_dt) >= t.range_start
),
/* ===== 异常运单判定（履约剔异常，同 03f） ===== */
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
/* 首活 = 最早卸货日。TMS 与撮合/网货都走运单卸货，不用货源创建日 / TMS 运单创建日。
 * 全历史取最早，统计窗只限制后面的事件，避免窗内首单被当成历史首活。
 */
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
/* ===== 举措池（投流新口径，同 03f） ===== */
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
/* ===== 履约运单 + 运单类型 + 举措命中 ===== */
waybill_hit AS (
    SELECT
        waybill.waybill_id,
        waybill.shipper_company_id,
        DATE(waybill.unload_time) AS event_dt,
        CASE
            WHEN waybill.invoice_type = 20 THEN '网货'
            WHEN waybill.invoice_type = 10 AND waybill.tms_flag = 10 THEN 'TMS'
            ELSE '撮合'
        END AS waybill_type,
        cf.first_dt,
        CASE
            WHEN cf.first_dt IS NULL THEN NULL
            WHEN cf.first_dt >= DATE_FORMAT(DATE(waybill.unload_time), '%Y-%m-01') THEN '新货主'
            ELSE '老货主'
        END AS shipper_type,
        CASE WHEN wxx.sales_lv1_company_id IS NOT NULL THEN 1 ELSE 0 END AS hit_offline,
        CASE WHEN zm.company_id IS NOT NULL THEN 1 ELSE 0 END AS hit_zm,
        CASE WHEN tl.company_id IS NOT NULL THEN 1 ELSE 0 END AS hit_tl,
        CASE WHEN dx.company_name_dx IS NOT NULL THEN 1 ELSE 0 END AS hit_dx,
        CASE WHEN dd.company_name_dd IS NOT NULL THEN 1 ELSE 0 END AS hit_dd,
        CASE
            WHEN wxx.sales_lv1_company_id IS NULL
             AND zm.company_id IS NULL
             AND tl.company_id IS NULL
             AND dx.company_name_dx IS NULL
             AND dd.company_name_dd IS NULL
            THEN 1 ELSE 0
        END AS hit_wxx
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
    CROSS JOIN tim t
    WHERE DATE(waybill.unload_time) >= t.data_start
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
),
waybill_split AS (
    SELECT
        wh.*,
        wh.hit_zm + wh.hit_tl + wh.hit_dx + wh.hit_dd + wh.hit_wxx AS hit_cnt
    FROM waybill_hit wh
    LEFT JOIN abnormal_waybill abn ON abn.waybill_id = wh.waybill_id
    WHERE abn.waybill_id IS NULL
),
waybill_initiative AS (
    SELECT event_dt, first_dt, shipper_type, waybill_type, waybill_id, '货主招募' AS initiative,
           CASE WHEN hit_zm = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END AS weight,
           CASE WHEN hit_offline = 0 AND hit_zm = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END AS zbh_weight
    FROM waybill_split WHERE hit_cnt > 0
    UNION ALL
    SELECT event_dt, first_dt, shipper_type, waybill_type, waybill_id, '投流',
           CASE WHEN hit_tl = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END,
           CASE WHEN hit_offline = 0 AND hit_tl = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END
    FROM waybill_split WHERE hit_cnt > 0
    UNION ALL
    SELECT event_dt, first_dt, shipper_type, waybill_type, waybill_id, '电销',
           CASE WHEN hit_dx = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END,
           CASE WHEN hit_offline = 0 AND hit_dx = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END
    FROM waybill_split WHERE hit_cnt > 0
    UNION ALL
    SELECT event_dt, first_dt, shipper_type, waybill_type, waybill_id, '调度',
           CASE WHEN hit_dd = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END,
           CASE WHEN hit_offline = 0 AND hit_dd = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END
    FROM waybill_split WHERE hit_cnt > 0
    UNION ALL
    SELECT event_dt, first_dt, shipper_type, waybill_type, waybill_id, '无线下销售归属',
           CASE WHEN hit_wxx = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END,
           CASE WHEN hit_offline = 0 AND hit_wxx = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END
    FROM waybill_split WHERE hit_cnt > 0
    UNION ALL
    SELECT event_dt, first_dt, shipper_type, waybill_type, waybill_id, '线下',
           CASE WHEN hit_offline = 1 THEN 1.0 ELSE 0 END,
           0.0
    FROM waybill_split
),
waybill_initiative_filtered AS (
    SELECT * FROM waybill_initiative
    WHERE weight > 0 AND first_dt IS NOT NULL
),
metric_sides AS (
    SELECT '月' AS stat_granularity, 'cur' AS side, mm.mon AS period_start,
           f.initiative, f.shipper_type, f.waybill_type,
           SUM(f.weight) AS metric_value,
           SUM(f.zbh_weight) AS zbh_value
    FROM waybill_initiative_filtered f
    INNER JOIN month_meta mm
        ON DATE_FORMAT(f.event_dt, '%Y-%m-01') = mm.mon
       AND DAY(f.event_dt) <= mm.cutoff_dom
    GROUP BY mm.mon, f.initiative, f.shipper_type, f.waybill_type
    UNION ALL
    SELECT '月', 'prev', mm.mon, f.initiative, f.shipper_type, f.waybill_type,
           SUM(f.weight),
           SUM(f.zbh_weight)
    FROM waybill_initiative_filtered f
    INNER JOIN month_meta mm
        ON DATE_FORMAT(f.event_dt, '%Y-%m-01') = mm.prev_mon
       AND DAY(f.event_dt) <= LEAST(mm.cutoff_dom, DAY(LAST_DAY(mm.prev_mon)))
    GROUP BY mm.mon, f.initiative, f.shipper_type, f.waybill_type
    UNION ALL
    SELECT '周', 'cur', w.week_start, f.initiative,
           CASE WHEN f.first_dt >= w.week_start THEN '新货主' ELSE '老货主' END,
           f.waybill_type,
           SUM(f.weight),
           SUM(f.zbh_weight)
    FROM waybill_initiative_filtered f
    INNER JOIN week_meta w
        ON f.event_dt >= w.week_start AND f.event_dt <= w.week_end
    GROUP BY w.week_start, f.initiative,
           CASE WHEN f.first_dt >= w.week_start THEN '新货主' ELSE '老货主' END,
           f.waybill_type
    UNION ALL
    SELECT '周', 'prev', w.week_start, f.initiative,
           CASE WHEN f.first_dt >= w.prev_week_start THEN '新货主' ELSE '老货主' END,
           f.waybill_type,
           SUM(f.weight),
           SUM(f.zbh_weight)
    FROM waybill_initiative_filtered f
    INNER JOIN week_meta w
        ON f.event_dt >= w.prev_week_start
       AND f.event_dt <= DATE_ADD(w.prev_week_start, INTERVAL w.span_days DAY)
    GROUP BY w.week_start, f.initiative,
           CASE WHEN f.first_dt >= w.prev_week_start THEN '新货主' ELSE '老货主' END,
           f.waybill_type
),
metric_pivot AS (
    SELECT
        stat_granularity,
        period_start,
        initiative,
        shipper_type,
        waybill_type,
        MAX(CASE WHEN side = 'cur' THEN metric_value END) AS metric_value,
        COALESCE(MAX(CASE WHEN side = 'prev' THEN metric_value END), 0) AS prev_metric_value,
        MAX(CASE WHEN side = 'cur' THEN zbh_value END) AS zbh_value
    FROM metric_sides
    GROUP BY
        stat_granularity, period_start, initiative, shipper_type, waybill_type
),
/* 举措 × 新老：跨运单类型加总，占比按加总后的单量重算 */
metric_roll AS (
    SELECT
        stat_granularity,
        period_start,
        initiative,
        shipper_type,
        '合计' AS waybill_type,
        SUM(metric_value) AS metric_value,
        SUM(prev_metric_value) AS prev_metric_value,
        SUM(zbh_value) AS zbh_value
    FROM metric_pivot
    GROUP BY stat_granularity, period_start, initiative, shipper_type
),
metric_out AS (
    SELECT * FROM metric_pivot
    UNION ALL
    SELECT * FROM metric_roll
)
SELECT
    CONCAT(initiative, '-', shipper_type, '-', waybill_type, '-成交运单量') AS 主键,
    CASE stat_granularity WHEN '月' THEN '月度' WHEN '周' THEN '周度' END AS 月周标识,
    period_start AS 周期起始日,
    initiative AS 举措,
    shipper_type AS 新老货主,
    waybill_type AS 运单类型,
    metric_value AS 成交运单量,
    zbh_value AS 自闭环运单量,
    ROUND(zbh_value * 100.0 / NULLIF(metric_value, 0), 2) AS 自闭环占比_pct,
    prev_metric_value AS 上月同期运单量,
    ROUND(
        (metric_value - prev_metric_value) * 1.0 / NULLIF(prev_metric_value, 0),
        4
    ) AS 较上月同期
FROM metric_out
WHERE metric_value IS NOT NULL
ORDER BY
    CASE stat_granularity WHEN '月' THEN 1 WHEN '周' THEN 2 END,
    period_start,
    CASE initiative
        WHEN '货主招募' THEN 1 WHEN '投流' THEN 2 WHEN '电销' THEN 3
        WHEN '调度' THEN 4 WHEN '线下' THEN 5 WHEN '无线下销售归属' THEN 6 ELSE 99
    END,
    CASE shipper_type WHEN '新货主' THEN 1 WHEN '老货主' THEN 2 ELSE 99 END,
    CASE waybill_type WHEN '合计' THEN 0 WHEN '撮合' THEN 1 WHEN 'TMS' THEN 2 WHEN '网货' THEN 3 ELSE 99 END;
