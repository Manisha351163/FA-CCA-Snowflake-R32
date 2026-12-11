-- Financial Analytics CCA | Test Student | 1BM23CS032 | R = 32
-- All statements run in Snowflake (fa_db.market)

-- A2 rows loaded per instrument (before cleaning)
SELECT ticker, COUNT(*) AS rows_raw, COUNT(DISTINCT trade_date) AS distinct_dates,
       COUNT_IF(close IS NULL) AS null_close, MIN(trade_date) AS first_date, MAX(trade_date) AS last_date
FROM fa_db.market.raw_prices GROUP BY ticker ORDER BY ticker;

-- B1 duplicate (ticker, date) rows
SELECT COALESCE(SUM(c - 1), 0) AS duplicate_rows
FROM (SELECT ticker, trade_date, COUNT(*) AS c FROM fa_db.market.raw_prices GROUP BY ticker, trade_date HAVING COUNT(*) > 1);

-- B2 remove duplicates
CREATE OR REPLACE TABLE fa_db.market.dedup_prices AS
SELECT ticker, TO_DATE(trade_date) AS trade_date, open, high, low, close, volume
FROM fa_db.market.raw_prices
QUALIFY ROW_NUMBER() OVER (PARTITION BY ticker, trade_date ORDER BY volume DESC) = 1;

-- B3 align to NSEI calendar + forward-fill prices
CREATE OR REPLACE TABLE fa_db.market.all_prices AS
WITH cal AS (SELECT trade_date FROM fa_db.market.dedup_prices WHERE ticker = 'NSEI'),
     tk  AS (SELECT DISTINCT ticker FROM fa_db.market.dedup_prices WHERE ticker <> 'BTC_USD'),
     grid AS (SELECT t.ticker, c.trade_date FROM tk t CROSS JOIN cal c),
     j AS (
       SELECT g.ticker, g.trade_date, d.close AS raw_close,
              LAST_VALUE(d.close) IGNORE NULLS OVER (PARTITION BY g.ticker ORDER BY g.trade_date
                     ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS close_ff
       FROM grid g LEFT JOIN fa_db.market.dedup_prices d
         ON d.ticker = g.ticker AND d.trade_date = g.trade_date)
SELECT ticker, trade_date, close_ff AS close, (raw_close IS NULL) AS is_filled
FROM j WHERE close_ff IS NOT NULL
UNION ALL
SELECT ticker, trade_date, close, FALSE
FROM fa_db.market.dedup_prices WHERE ticker = 'BTC_USD' AND close IS NOT NULL;

-- B4 daily log-return view
CREATE OR REPLACE VIEW fa_db.market.returns AS
SELECT ticker, trade_date, close, is_filled,
       CASE WHEN is_filled THEN NULL
            ELSE LN(close / LAG(close) OVER (PARTITION BY ticker ORDER BY trade_date)) END AS log_ret
FROM fa_db.market.all_prices;

-- B5 rows after cleaning + gaps filled
SELECT ticker, COUNT(*) AS rows_clean, COUNT_IF(is_filled) AS gaps_filled, COUNT(DISTINCT trade_date) AS dates
FROM fa_db.market.all_prices GROUP BY ticker ORDER BY ticker;

-- C1 descriptive statistics
SELECT ticker, COUNT(log_ret) AS n_obs, AVG(log_ret) AS mean_ret, MEDIAN(log_ret) AS median_ret,
       STDDEV(log_ret) AS volatility, SKEW(log_ret) AS skewness, KURTOSIS(log_ret) AS excess_kurtosis
FROM fa_db.market.returns WHERE log_ret IS NOT NULL AND ticker IN ('HINDALCO','HDFCLIFE','BANKBARODA','ICICIBANK','TITAN','NSEI','BTC_USD')
GROUP BY ticker;

-- D1 5x5 correlation matrix
SELECT a.ticker AS s1, b.ticker AS s2, CORR(a.log_ret, b.log_ret) AS corr
FROM fa_db.market.returns a JOIN fa_db.market.returns b ON a.trade_date = b.trade_date
WHERE a.ticker IN ('HINDALCO','HDFCLIFE','BANKBARODA','ICICIBANK','TITAN') AND b.ticker IN ('HINDALCO','HDFCLIFE','BANKBARODA','ICICIBANK','TITAN') AND a.log_ret IS NOT NULL AND b.log_ret IS NOT NULL
GROUP BY a.ticker, b.ticker;

-- D2 base-100 price index
SELECT ticker, trade_date, 100 * close / FIRST_VALUE(close) OVER (PARTITION BY ticker ORDER BY trade_date) AS idx100
FROM fa_db.market.all_prices WHERE ticker IN ('HINDALCO','HDFCLIFE','BANKBARODA','ICICIBANK','TITAN') ORDER BY ticker, trade_date;

-- E1 historical + parametric VaR (99%, 7-day, Rs 10,00,000)
SELECT ticker,
  -PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY log_ret)                       AS hist_pct,
  -PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY log_ret) * 1000000          AS hist_1d_inr,
  -PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY log_ret) * 1000000 * SQRT(7) AS hist_hd_inr,
  2.326348 * STDDEV(log_ret)                                                      AS param_pct,
  2.326348 * STDDEV(log_ret) * 1000000                                         AS param_1d_inr,
  2.326348 * STDDEV(log_ret) * 1000000 * SQRT(7)                             AS param_hd_inr
FROM fa_db.market.returns WHERE log_ret IS NOT NULL AND ticker IN ('HINDALCO','HDFCLIFE','BANKBARODA','ICICIBANK','TITAN','NSEI','BTC_USD')
GROUP BY ticker;

-- E2 credit expected loss and stress
SELECT 'Base' AS scenario, 0.03 AS pd, 0.45 AS lgd, 700000 AS ead, 0.03*0.45*700000 AS expected_loss
UNION ALL
SELECT 'Stressed (PD x 3)', 0.03*3, 0.45, 700000, 0.03*3*0.45*700000;

-- F3 beta vs NIFTY 50
SELECT s.ticker, REGR_SLOPE(s.log_ret, m.log_ret) AS beta
FROM fa_db.market.returns s JOIN fa_db.market.returns m ON s.trade_date = m.trade_date AND m.ticker = 'NSEI'
WHERE s.ticker IN ('HINDALCO','HDFCLIFE','BANKBARODA','ICICIBANK','TITAN') AND s.log_ret IS NOT NULL AND m.log_ret IS NOT NULL
GROUP BY s.ticker;

-- F1 stock return series for annualisation / covariance
SELECT ticker, trade_date, log_ret FROM fa_db.market.returns
WHERE ticker IN ('HINDALCO','HDFCLIFE','BANKBARODA','ICICIBANK','TITAN') AND log_ret IS NOT NULL ORDER BY trade_date;

-- G1 3-sigma anomaly counts
WITH st AS (SELECT ticker, AVG(log_ret) AS m, STDDEV(log_ret) AS s, COUNT(log_ret) AS n
            FROM fa_db.market.returns WHERE log_ret IS NOT NULL GROUP BY ticker)
SELECT r.ticker, COUNT(*) AS outlier_days, MAX(x.n) AS n_days
FROM fa_db.market.returns r JOIN st x ON r.ticker = x.ticker
WHERE r.log_ret IS NOT NULL AND ABS(r.log_ret - x.m) > 3 * x.s AND r.ticker IN ('HINDALCO','HDFCLIFE','BANKBARODA','ICICIBANK','TITAN','NSEI','BTC_USD')
GROUP BY r.ticker;

-- G1b list of anomaly days (stocks)
WITH st AS (SELECT ticker, AVG(log_ret) AS m, STDDEV(log_ret) AS s
            FROM fa_db.market.returns WHERE log_ret IS NOT NULL GROUP BY ticker)
SELECT r.ticker, r.trade_date, ROUND(r.log_ret * 100, 2) AS return_pct, ROUND((r.log_ret - x.m) / x.s, 2) AS z_score
FROM fa_db.market.returns r JOIN st x ON r.ticker = x.ticker
WHERE r.log_ret IS NOT NULL AND ABS(r.log_ret - x.m) > 3 * x.s AND r.ticker IN ('HINDALCO','HDFCLIFE','BANKBARODA','ICICIBANK','TITAN')
ORDER BY ABS((r.log_ret - x.m) / x.s) DESC;

-- F4 30-day rolling volatility
SELECT trade_date,
       CASE WHEN COUNT(log_ret) OVER (ORDER BY trade_date ROWS BETWEEN 29 PRECEDING AND CURRENT ROW) >= 30
            THEN STDDEV(log_ret) OVER (ORDER BY trade_date ROWS BETWEEN 29 PRECEDING AND CURRENT ROW) END AS roll_vol_30
FROM fa_db.market.returns WHERE ticker = 'BANKBARODA' ORDER BY trade_date;

-- D3 OHLC for candlestick
SELECT trade_date, open, high, low, close FROM fa_db.market.dedup_prices
WHERE ticker = 'BANKBARODA' AND TO_CHAR(trade_date, 'YYYY-MM') = '2025-08' ORDER BY trade_date;

