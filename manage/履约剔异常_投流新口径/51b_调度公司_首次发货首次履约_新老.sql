/* 调度公司：首次发货时间、首次履约时间、新老标签
 * 一行 = 一个调度公司。用来核对新老标签和两个时间是否打架。
 *
 * 调度 = 公司名命中 match_shipper_dispatching_leads_info（同 51，按名称，不按公司ID）
 * 首次发货 = 全历史更早的那个时间点：
 *   TMS 运单创建（tms_flag=10 的 waybill_create_time）
 *   ∪ 货源发布（goods_status<>10 的 create_dt）
 *   发货不剔异常，对齐 03f 的发货口径
 * 首次履约 = 全历史最早卸货时间 unload_time（履约剔异常，同 51 首活）
 *   load_time / unload_time 均非空，剔除异常剔除和申诉中，申诉成功算履约
 * 新老对齐 51 / 03g，按首次履约日，不按发货日：
 *   首次履约日 >= 统计月月初且 <= 截止日 → 新货主
 *   首次履约日 < 统计月月初 → 老货主
 *   没有履约，或首次履约日晚于截止日 → 未履约
 * 另给一列发货新老，只供对照，不作为标签
 *
 * 改统计月：tim.mon_start / as_of_dt
 */
WITH tim AS (
    SELECT
        DATE '2026-11-01' AS mon_start,
        DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY) AS as_of_dt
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
dd_name AS (
    SELECT DISTINCT company_name
    FROM match_shipper_dispatching_leads_info
    WHERE company_name IS NOT NULL
      AND company_name <> ''
),
comp AS (
    SELECT
        company_id,
        MAX(company_name) AS company_name
    FROM dwd_vlsp_mt_em_company_manage_info_minf
    WHERE company_id IS NOT NULL
      AND company_id <> ''
      AND is_fake_company_apply_user = '0'
      AND company_id NOT IN (
          '065d39e9afac48d8a0bdc5896c18d96c',
          '1993982792389951488',
          '1993985265305452544',
          '1994003031330062336'
      )
    GROUP BY company_id
),
/* 运单上的公司名也能命中调度名单，避免主数据名称和运单名称不一致时漏公司 */
wb_name AS (
    SELECT
        process_shipper_company_id AS company_id,
        MAX(process_shipper_company_name) AS company_name
    FROM dwd.dwd_vlsp_mt_match_waybill_match_business_process_minf
    WHERE process_shipper_company_id IS NOT NULL
      AND process_shipper_company_id <> ''
      AND process_shipper_company_name IS NOT NULL
      AND process_shipper_company_name <> ''
    GROUP BY process_shipper_company_id
),
dd_company AS (
    SELECT
        company_id,
        MAX(company_name) AS company_name
    FROM (
        SELECT c.company_id, c.company_name
        FROM comp c
        JOIN dd_name d
            ON d.company_name = c.company_name
        UNION ALL
        SELECT w.company_id, w.company_name
        FROM wb_name w
        JOIN dd_name d
            ON d.company_name = w.company_name
        WHERE w.company_id NOT IN (
            '065d39e9afac48d8a0bdc5896c18d96c',
            '1993982792389951488',
            '1993985265305452544',
            '1994003031330062336'
        )
    ) u
    GROUP BY company_id
),
ship_evt AS (
    SELECT
        shipper_company_id AS company_id,
        waybill_create_time AS event_ts,
        'TMS运单创建' AS event_type,
        waybill_id AS event_id
    FROM dwd_vlsp_mt_match_waybill_tms_business_process_minf
    WHERE COALESCE(shipper_company_id, '') NOT IN (
        '065d39e9afac48d8a0bdc5896c18d96c',
        '1993982792389951488',
        '1993985265305452544',
        '1994003031330062336'
    )
      AND tms_flag = 10
      AND waybill_create_time IS NOT NULL
    UNION ALL
    SELECT
        publish_company_id AS company_id,
        create_dt AS event_ts,
        '货源发布' AS event_type,
        goods_id AS event_id
    FROM dwd_vlsp_mt_em_goods_manage_info_minf
    WHERE goods_status <> 10
      AND COALESCE(publish_company_id, '') NOT IN (
          '065d39e9afac48d8a0bdc5896c18d96c',
          '1993982792389951488',
          '1993985265305452544',
          '1994003031330062336'
      )
      AND goods_id NOT IN ('CHQY20251204000000016246', 'CHQY20251211000000012094')
      AND create_dt IS NOT NULL
),
ship_one AS (
    SELECT company_id, event_ts, event_type, event_id
    FROM (
        SELECT
            company_id,
            event_ts,
            event_type,
            event_id,
            ROW_NUMBER() OVER (
                PARTITION BY company_id
                ORDER BY event_ts, event_type, event_id
            ) AS rn
        FROM ship_evt
    ) s
    WHERE rn = 1
),
fulfill_one AS (
    SELECT company_id, unload_time, waybill_id
    FROM (
        SELECT
            waybill.process_shipper_company_id AS company_id,
            waybill.unload_time,
            waybill.waybill_id,
            ROW_NUMBER() OVER (
                PARTITION BY waybill.process_shipper_company_id
                ORDER BY waybill.unload_time, waybill.waybill_id
            ) AS rn
        FROM dwd.dwd_vlsp_mt_match_waybill_match_business_process_minf waybill
        LEFT JOIN abnormal_waybill abn
            ON abn.waybill_id = waybill.waybill_id
        WHERE waybill.unload_time IS NOT NULL
          AND waybill.load_time IS NOT NULL
          AND waybill.waybill_status NOT IN (540, 100)
          AND abn.waybill_id IS NULL
          AND COALESCE(waybill.process_shipper_company_id, '') NOT IN (
              '065d39e9afac48d8a0bdc5896c18d96c',
              '1993982792389951488',
              '1993985265305452544',
              '1994003031330062336'
          )
          AND (
              waybill.tms_flag = 20
              OR (waybill.tms_flag = 10 AND waybill.driver_operate_accept_time IS NOT NULL)
          )
    ) f
    WHERE rn = 1
)
SELECT
    d.company_id AS 公司ID,
    d.company_name AS 公司名称,
    s.event_ts AS 首次发货时间,
    s.event_type AS 首次发货来源,
    s.event_id AS 首次发货单号,
    f.unload_time AS 首次履约时间,
    f.waybill_id AS 首次履约运单号,
    CASE
        WHEN f.unload_time IS NULL OR DATE(f.unload_time) > t.as_of_dt THEN '未履约'
        WHEN DATE(f.unload_time) >= t.mon_start THEN '新货主'
        ELSE '老货主'
    END AS 新老标签,
    CASE
        WHEN s.event_ts IS NULL OR DATE(s.event_ts) > t.as_of_dt THEN '未发货'
        WHEN DATE(s.event_ts) >= t.mon_start THEN '发货新'
        ELSE '发货老'
    END AS 发货新老对照,
    CASE
        WHEN s.event_ts IS NULL OR f.unload_time IS NULL THEN NULL
        ELSE DATEDIFF(DATE(f.unload_time), DATE(s.event_ts))
    END AS 发货至履约天数
FROM dd_company d
LEFT JOIN ship_one s
    ON s.company_id = d.company_id
LEFT JOIN fulfill_one f
    ON f.company_id = d.company_id
CROSS JOIN tim t
ORDER BY
    CASE
        WHEN f.unload_time IS NULL OR DATE(f.unload_time) > t.as_of_dt THEN 3
        WHEN DATE(f.unload_time) >= t.mon_start THEN 1
        ELSE 2
    END,
    f.unload_time,
    d.company_id
;
