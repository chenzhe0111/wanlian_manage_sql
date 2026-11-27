/* 月度新老货主 | 对齐整合表第七部分（举措 × 新增/留存）| 投流新口径 + 履约剔异常
 * 【本文件】49 + 投流新口径 + 履约剔异常；不覆盖 manage/49_月度新老货主_对齐整合表.sql
 *
 * 相对原 49：
 *   A) 投流：company_tl + tl_user 升级为新口径（同 01d / 03e / 03f）
 *   B) 成交运单：accept_dt → unload_time；要求 load/unload 非空；剔异常剔除+申诉中（同 01c / 03f）
 *   C) 运单池：非线下命中时剔除微信体系部门名货主（同 01c / 46c）
 *
 * 投流新口径：
 *   1) 投放业务表：emp_user_id / psn_user_id / co_id 账户链路
 *   2) 拼表单投放
 *   3) 卓易通：hc_release_enter + app_channel=zyt（≥2026-09-01）
 *   4) 企业池：非假企货主；注册账号池按账户类型取个人侧 ID
 *
 * 新老（同 03f 首活按卸货；TMS / 撮合 / 网货同一口径）：
 *   first_dt = 公司最早卸货日 MIN(unload_time)，公司键 = process_shipper_company_id
 *   来源：dwd_vlsp_mt_match_waybill_match_business_process_minf（全历史，不截统计窗）
 *   履约条件同成交：load/unload 非空、剔异常剔除+申诉中、状态与 tms_flag 同 waybill_hit
 *   月度：first_dt >= 事件所在月月初 → 新货主，否则老货主
 *
 * 自闭环（同 03g / 46c）= 线上且 hit_offline=0：
 *   举措行取等权权重里 hit_offline=0 的部分
 *   占比 = 该行自闭环运单量 / 该行成交运单量，百分数（2.18 = 2.18%）
 *   只挂在举措×新老的成交运单上；注册/认证/发货、投流宽口径不拆自闭环
 *
 * 其余（注册/认证/发货货主、等权分摊结构）同 49：
 *   1) 发货货主 / 成交货主 / 成交运单：四举措等权分摊
 *   2) 电销、货主招募的注册/认证：全量记在新货主
 *   3) 投流注册账号/注册企业/认证企业：宽口径，不拆新老
 *   4) 只出月度；截止日 = 昨天（T-1）
 *
 * 对齐飞书：https://wanlianyida.feishu.cn/sheets/L91EsEtAohwjhStD4y6cYLCGnVe 整合表
 * 改日期：tim.range_start / range_end
 * 挂定时：需在 Quick BI 更新 f181db8dd61c 对应数据集后再切
 */
WITH tim AS (
    SELECT
        DATE '2026-08-01' AS range_start,                 /* 对照整合表从 8 月起 */
        DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY) AS range_end
),
/* ===== 异常运单判定（履约新口径，同 01c / 03f） ===== */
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
comp AS (
    SELECT
        SUBSTR(create_date, 1, 10) AS register_dt,
        CASE
            WHEN original_company_type IN (5, 7, 8)
             AND license_aptitude_status = 3
                THEN SUBSTR(license_aptitude_time, 1, 10)
            WHEN original_company_type IN (1, 2, 3, 4)
             AND license_aptitude_status = 3
             AND authorize_audit_status = 30
                THEN SUBSTR(
                    IF(license_aptitude_time > authorize_audit_time,
                       license_aptitude_time,
                       authorize_audit_time),
                    1, 10
                )
        END AS audit_dt,
        company_id,
        company_name
    FROM dwd_vlsp_mt_em_company_manage_info_minf
    WHERE company_id IS NOT NULL
      AND is_fake_company_apply_user = '0'
),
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
/* 首活 = 最早卸货日。TMS 与撮合/网货都走运单卸货，不用货源创建日 / TMS 运单创建日。
 * 全历史取最早，统计窗只限制后面的事件，避免窗内首单被当成历史首活。
 * 新老在各 fact 里按「事件月月初」动态判定。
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
company_zm AS (
    SELECT DISTINCT invitee_id AS company_id
    FROM dwd_vlsp_mt_user_recruitment_business_process_minf
    WHERE activity_title = '货主招募活动'
      AND invitee_id IS NOT NULL
      AND invitee_id <> ''
),
/* 投流新口径：信息流/搜索/商店/表单投放 ∪ 拼表单 ∪ 卓易通 → 货主企业（同 01d / 03e） */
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
company_pool AS (
    SELECT company_id, company_name FROM comp
    UNION
    SELECT DISTINCT
        process_shipper_company_id AS company_id,
        process_shipper_company_name AS company_name
    FROM dwd.dwd_vlsp_mt_match_waybill_match_business_process_minf
    WHERE process_shipper_company_id IS NOT NULL
),
company_initiative AS (
    SELECT company_id, '货主招募' AS initiative FROM company_zm
    UNION
    SELECT company_id, '投流' FROM company_tl
    UNION
    SELECT cp.company_id, '电销'
    FROM company_pool cp
    INNER JOIN company_dx dx ON dx.company_name_dx = cp.company_name
    UNION
    SELECT cp.company_id, '调度'
    FROM company_pool cp
    INNER JOIN company_dd dd ON dd.company_name_dd = cp.company_name
    UNION
    SELECT company_id, '线下'
    FROM company_wxx
    WHERE sales_lv1_company_id IS NOT NULL
    UNION
    SELECT cp.company_id, '无线下销售归属'
    FROM company_pool cp
    LEFT JOIN company_wxx w  ON w.company_id = cp.company_id
    LEFT JOIN company_zm zm ON zm.company_id = cp.company_id
    LEFT JOIN company_tl tl ON tl.company_id = cp.company_id
    LEFT JOIN company_dx dx ON dx.company_name_dx = cp.company_name
    LEFT JOIN company_dd dd ON dd.company_name_dd = cp.company_name
    WHERE w.sales_lv1_company_id IS NULL
      AND zm.company_id IS NULL
      AND tl.company_id IS NULL
      AND dx.company_name_dx IS NULL
      AND dd.company_name_dd IS NULL
),
register_fact AS (
    SELECT
        c.company_id,
        ci.initiative,
        CASE
            WHEN cf.first_dt IS NULL THEN NULL
            WHEN cf.first_dt >= DATE_FORMAT(DATE(c.register_dt), '%Y-%m-01') THEN '新货主'
            ELSE '老货主'
        END AS shipper_type,
        DATE(c.register_dt) AS event_dt
    FROM comp c
    INNER JOIN company_initiative ci ON ci.company_id = c.company_id
    LEFT JOIN company_first cf ON cf.company_id = c.company_id
    CROSS JOIN tim t
    WHERE c.register_dt >= t.range_start
      AND c.register_dt <= t.range_end
),
certify_fact AS (
    SELECT
        c.company_id,
        ci.initiative,
        CASE
            WHEN cf.first_dt IS NULL THEN NULL
            WHEN cf.first_dt >= DATE_FORMAT(DATE(c.audit_dt), '%Y-%m-01') THEN '新货主'
            ELSE '老货主'
        END AS shipper_type,
        DATE(c.audit_dt) AS event_dt
    FROM comp c
    INNER JOIN company_initiative ci ON ci.company_id = c.company_id
    LEFT JOIN company_first cf ON cf.company_id = c.company_id
    CROSS JOIN tim t
    WHERE c.audit_dt IS NOT NULL
      AND c.audit_dt >= t.range_start
      AND c.audit_dt <= t.range_end
),
ship_fact AS (
    SELECT
        b.company_id,
        ci.initiative,
        CASE
            WHEN cf.first_dt >= DATE_FORMAT(DATE(b.create_dt), '%Y-%m-01') THEN '新货主'
            ELSE '老货主'
        END AS shipper_type,
        DATE(b.create_dt) AS event_dt
    FROM base b
    INNER JOIN company_initiative ci ON ci.company_id = b.company_id
    INNER JOIN company_first cf ON cf.company_id = b.company_id
    CROSS JOIN tim t
    WHERE b.create_dt >= t.range_start
      AND b.create_dt <= t.range_end
),
waybill_hit AS (
    SELECT
        waybill.waybill_id,
        waybill.shipper_company_id,
        DATE(waybill.unload_time) AS event_dt,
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
    WHERE DATE(waybill.unload_time) >= t.range_start
      AND DATE(waybill.unload_time) <= t.range_end
      AND waybill.load_time IS NOT NULL
      AND waybill.unload_time IS NOT NULL
      AND (
          wxx.sales_lv1_company_id IS NOT NULL
          OR NVL(waybill.shipper_company_name, '') NOT IN (
              SELECT DISTINCT dept_name
              FROM dim.dim_vlsp_weixin_biz_company_minf
          )
      )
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
    SELECT event_dt, shipper_company_id, shipper_type, waybill_id, '货主招募' AS initiative,
           CASE WHEN hit_zm = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END AS weight,
           CASE WHEN hit_offline = 0 AND hit_zm = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END AS zbh_weight
    FROM waybill_split WHERE hit_cnt > 0
    UNION ALL
    SELECT event_dt, shipper_company_id, shipper_type, waybill_id, '投流',
           CASE WHEN hit_tl = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END,
           CASE WHEN hit_offline = 0 AND hit_tl = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END
    FROM waybill_split WHERE hit_cnt > 0
    UNION ALL
    SELECT event_dt, shipper_company_id, shipper_type, waybill_id, '电销',
           CASE WHEN hit_dx = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END,
           CASE WHEN hit_offline = 0 AND hit_dx = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END
    FROM waybill_split WHERE hit_cnt > 0
    UNION ALL
    SELECT event_dt, shipper_company_id, shipper_type, waybill_id, '调度',
           CASE WHEN hit_dd = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END,
           CASE WHEN hit_offline = 0 AND hit_dd = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END
    FROM waybill_split WHERE hit_cnt > 0
    UNION ALL
    SELECT event_dt, shipper_company_id, shipper_type, waybill_id, '无线下销售归属',
           CASE WHEN hit_wxx = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END,
           CASE WHEN hit_offline = 0 AND hit_wxx = 1 THEN 1.0 / NULLIF(hit_cnt, 0) ELSE 0 END
    FROM waybill_split WHERE hit_cnt > 0
    UNION ALL
    SELECT event_dt, shipper_company_id, shipper_type, waybill_id, '线下',
           CASE WHEN hit_offline = 1 THEN 1.0 ELSE 0 END,
           0.0
    FROM waybill_split
),
waybill_initiative_filtered AS (
    SELECT * FROM waybill_initiative
    WHERE weight > 0 AND shipper_type IS NOT NULL
),

/* 投流宽口径注册账号池（投流新口径，同 03e） */
tl_user AS (
    SELECT DISTINCT
        CASE
            WHEN t1.account_type = 10 THEN ad.user_id
            ELSE t2.user_base_id
        END AS user_id,
        SUBSTR(ad.ad_time, 1, 10) AS ad_dt,
        COALESCE(SUBSTR(t1.register_time, 1, 10), SUBSTR(t2.register_time, 1, 10)) AS register_dt
    FROM (
        SELECT
            a.user_id,
            a.psn_user_id,
            a.emp_user_id,
            a.co_id,
            a.create_time AS ad_time
        FROM dwd_vlsp_mt_bt_advertise_placement_business_process_minf a
        WHERE a.user_id <> ''
        UNION ALL
        SELECT
            b.user_base_id AS user_id,
            CAST(NULL AS STRING) AS psn_user_id,
            CAST(NULL AS STRING) AS emp_user_id,
            CAST(NULL AS STRING) AS co_id,
            a.clue_time AS ad_time
        FROM match_shipper_table_advertise_info a
        LEFT JOIN dwd_vlsp_mt_em_user_manage_info_minf b
            ON a.telephone = b.telephone
        WHERE b.user_base_id <> ''
        UNION ALL
        SELECT
            user_base_id AS user_id,
            CAST(NULL AS STRING) AS psn_user_id,
            CAST(NULL AS STRING) AS emp_user_id,
            CAST(NULL AS STRING) AS co_id,
            MIN(event_time) AS ad_time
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
    WHERE (t1.is_shipper = 1 OR t2.is_shipper = 1)
      AND t1.is_fake_user = '0'
      AND CASE
            WHEN t1.account_type = 10 THEN ad.user_id
            ELSE t2.user_base_id
          END IS NOT NULL
),
/* 注册账号-宽口径：ktf_zc_acct_cnt，按个人注册日归期 */
tl_register_account_base AS (
    SELECT
        DATE(u.register_dt) AS event_dt,
        u.user_id
    FROM tl_user u
    CROSS JOIN tim t
    WHERE u.register_dt IS NOT NULL
      AND u.register_dt >= t.range_start
      AND u.register_dt <= t.range_end
),
tl_register_comp_base AS (
    SELECT
        DATE(c.register_dt) AS event_dt,
        c.company_id
    FROM comp c
    INNER JOIN company_tl tl ON tl.company_id = c.company_id
    CROSS JOIN tim t
    WHERE c.register_dt >= t.range_start
      AND c.register_dt <= t.range_end
),
tl_certify_comp_base AS (
    SELECT
        DATE(c.audit_dt) AS event_dt,
        c.company_id
    FROM comp c
    INNER JOIN company_tl tl ON tl.company_id = c.company_id
    CROSS JOIN tim t
    WHERE c.audit_dt IS NOT NULL
      AND c.audit_dt >= t.range_start
      AND c.audit_dt <= t.range_end
),

month_metric AS (
    SELECT DATE_FORMAT(event_dt, '%Y-%m-01') AS mon,
           initiative, '新货主' AS shipper_type, '注册企业数' AS metric_type,
           COUNT(DISTINCT company_id) AS metric_value
    FROM register_fact
    WHERE initiative IN ('电销', '货主招募')
    GROUP BY DATE_FORMAT(event_dt, '%Y-%m-01'), initiative
    UNION ALL
    SELECT DATE_FORMAT(event_dt, '%Y-%m-01'), initiative, '新货主', '认证企业数',
           COUNT(DISTINCT company_id)
    FROM certify_fact
    WHERE initiative IN ('电销', '货主招募')
    GROUP BY DATE_FORMAT(event_dt, '%Y-%m-01'), initiative
    UNION ALL
    SELECT DATE_FORMAT(event_dt, '%Y-%m-01'), initiative, shipper_type, '注册企业数',
           COUNT(DISTINCT company_id)
    FROM register_fact
    WHERE shipper_type IS NOT NULL
      AND initiative = '调度'
    GROUP BY DATE_FORMAT(event_dt, '%Y-%m-01'), initiative, shipper_type
    UNION ALL
    SELECT DATE_FORMAT(event_dt, '%Y-%m-01'), initiative, shipper_type, '认证企业数',
           COUNT(DISTINCT company_id)
    FROM certify_fact
    WHERE shipper_type IS NOT NULL
      AND initiative = '调度'
    GROUP BY DATE_FORMAT(event_dt, '%Y-%m-01'), initiative, shipper_type
    UNION ALL
    SELECT DATE_FORMAT(event_dt, '%Y-%m-01'), initiative, shipper_type, '发货货主数',
           COUNT(DISTINCT company_id)
    FROM ship_fact
    WHERE initiative IN ('货主招募', '电销', '投流', '调度')
    GROUP BY DATE_FORMAT(event_dt, '%Y-%m-01'), initiative, shipper_type
    UNION ALL
    SELECT DATE_FORMAT(event_dt, '%Y-%m-01'), initiative, shipper_type, '成交货主数',
           COUNT(DISTINCT shipper_company_id)
    FROM waybill_initiative_filtered
    WHERE initiative IN ('货主招募', '电销', '投流', '调度')
    GROUP BY DATE_FORMAT(event_dt, '%Y-%m-01'), initiative, shipper_type
    UNION ALL
    SELECT DATE_FORMAT(event_dt, '%Y-%m-01'), initiative, shipper_type, '成交运单量',
           SUM(weight)
    FROM waybill_initiative_filtered
    WHERE initiative IN ('货主招募', '电销', '投流', '调度')
    GROUP BY DATE_FORMAT(event_dt, '%Y-%m-01'), initiative, shipper_type
    UNION ALL
    SELECT DATE_FORMAT(event_dt, '%Y-%m-01'), initiative, shipper_type, '自闭环运单量',
           SUM(zbh_weight)
    FROM waybill_initiative_filtered
    WHERE initiative IN ('货主招募', '电销', '投流', '调度')
    GROUP BY DATE_FORMAT(event_dt, '%Y-%m-01'), initiative, shipper_type
),
tl_wide AS (
    SELECT DATE_FORMAT(event_dt, '%Y-%m-01') AS mon, '注册账号' AS metric_type, COUNT(DISTINCT user_id) AS metric_value
    FROM tl_register_account_base
    GROUP BY DATE_FORMAT(event_dt, '%Y-%m-01')
    UNION ALL
    SELECT DATE_FORMAT(event_dt, '%Y-%m-01'), '注册企业数', COUNT(DISTINCT company_id)
    FROM tl_register_comp_base
    GROUP BY DATE_FORMAT(event_dt, '%Y-%m-01')
    UNION ALL
    SELECT DATE_FORMAT(event_dt, '%Y-%m-01'), '认证企业数', COUNT(DISTINCT company_id)
    FROM tl_certify_comp_base
    GROUP BY DATE_FORMAT(event_dt, '%Y-%m-01')
),
pivoted AS (
    SELECT
        mon,
        initiative,
        shipper_type,
        SUM(CASE WHEN metric_type = '发货货主数' THEN metric_value END) AS ship_cnt,
        SUM(CASE WHEN metric_type = '成交货主数' THEN metric_value END) AS deal_cnt,
        SUM(CASE WHEN metric_type = '成交运单量' THEN metric_value END) AS waybill_cnt,
        SUM(CASE WHEN metric_type = '自闭环运单量' THEN metric_value END) AS zbh_cnt,
        SUM(CASE WHEN metric_type = '注册企业数' THEN metric_value END) AS reg_cnt,
        SUM(CASE WHEN metric_type = '认证企业数' THEN metric_value END) AS audit_cnt
    FROM month_metric
    GROUP BY mon, initiative, shipper_type
),
out_rows AS (
    SELECT
        DATE_FORMAT(p.mon, '%Y-%m') AS 月份,
        '举措新老' AS 维度层级,
        CONCAT(p.initiative, '-', p.shipper_type) AS 维度,
        CASE p.shipper_type WHEN '新货主' THEN '新增' WHEN '老货主' THEN '留存' END AS 表内新老,
        ROUND(p.ship_cnt, 0) AS 发货货主数,
        ROUND(p.deal_cnt, 0) AS 成交货主数,
        ROUND(p.waybill_cnt, 2) AS 成交运单量,
        ROUND(p.waybill_cnt / 10000.0, 4) AS 成交运单_万单,
        ROUND(p.zbh_cnt, 2) AS 自闭环运单量,
        ROUND(p.zbh_cnt / 10000.0, 4) AS 自闭环运单_万单,
        ROUND(p.zbh_cnt * 100.0 / NULLIF(p.waybill_cnt, 0), 2) AS 自闭环占比_pct,
        ROUND(p.deal_cnt / NULLIF(p.ship_cnt, 0), 4) AS 货主成交率,
        ROUND(p.waybill_cnt / NULLIF(p.deal_cnt, 0), 2) AS 单货主成交运单数,
        ROUND(p.reg_cnt, 0) AS 注册企业数,
        ROUND(p.audit_cnt, 0) AS 认证企业数,
        CASE CONCAT(p.initiative, '-', p.shipper_type)
            WHEN '货主招募-新货主' THEN '七、裂变-新增（运单/发货货主/成交货主）'
            WHEN '货主招募-老货主' THEN '七、裂变-留存（运单/发货货主/成交货主）'
            WHEN '电销-新货主' THEN '七、电销-新增（运单/发货货主/成交货主）'
            WHEN '电销-老货主' THEN '七、电销-留存（运单/发货货主/成交货主）'
            WHEN '投流-新货主' THEN '七、投流-新增（运单/发货货主/成交货主）'
            WHEN '投流-老货主' THEN '七、投流-留存（运单/发货货主/成交货主）'
            WHEN '调度-新货主' THEN '七、调度-新增运单'
            WHEN '调度-老货主' THEN '七、调度-留存运单'
        END AS sheet1_对齐行,
        CASE CONCAT(p.initiative, '-', p.shipper_type)
            WHEN '货主招募-新货主' THEN 1 WHEN '货主招募-老货主' THEN 2
            WHEN '电销-新货主' THEN 3 WHEN '电销-老货主' THEN 4
            WHEN '投流-新货主' THEN 5 WHEN '投流-老货主' THEN 6
            WHEN '调度-新货主' THEN 7 WHEN '调度-老货主' THEN 8
            ELSE 99
        END AS sort_key
    FROM pivoted p
    UNION ALL
    SELECT
        DATE_FORMAT(w.mon, '%Y-%m'),
        '投流宽口径',
        '投流-整体',
        '整体',
        NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
        ROUND(SUM(CASE WHEN w.metric_type = '注册企业数' THEN w.metric_value END), 0),
        ROUND(SUM(CASE WHEN w.metric_type = '认证企业数' THEN w.metric_value END), 0),
        '七、投流-转化漏斗（注册企业/认证企业）',
        9
    FROM tl_wide w
    GROUP BY w.mon
    UNION ALL
    SELECT
        DATE_FORMAT(w.mon, '%Y-%m'),
        '投流宽口径',
        '投流-注册账号',
        '整体',
        NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
        ROUND(w.metric_value, 0),
        NULL,
        '七、投流-注册账户数',
        10
    FROM tl_wide w
    WHERE w.metric_type = '注册账号'
)
SELECT
    月份, 维度层级, 维度, 表内新老,
    发货货主数, 成交货主数, 成交运单量, 成交运单_万单,
    自闭环运单量, 自闭环运单_万单, 自闭环占比_pct,
    货主成交率, 单货主成交运单数,
    注册企业数, 认证企业数,
    sheet1_对齐行
FROM out_rows
ORDER BY 月份, sort_key
;
