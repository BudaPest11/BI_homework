USE GoldStockDW;
GO

/* Job 1: start of an ETL run.
   Empties the stage tables, closes an interrupted run, writes a 'Running' log row
   and returns the RunId and the first date to request from the API. */
CREATE OR ALTER PROCEDURE dwh.usp_EtlStart
    @StartDate varchar(10)                   -- project parameter, e.g. '1990-01-01'
AS
BEGIN
    SET NOCOUNT ON;

    TRUNCATE TABLE stg.StockPrice;
    TRUNCATE TABLE stg.GoldPrice;
    TRUNCATE TABLE stg.Cpi;

    -- close a previous run that never finished
    UPDATE dwh.EtlLog
       SET [Status] = 'Failed', EndTime = SYSDATETIME(), [Message] = N'Félbeszakadt futás'
     WHERE [Status] = 'Running';

    -- incremental load: request data from 10 days before the last loaded day
    DECLARE @Start date = CONVERT(date, @StartDate, 23);
    DECLARE @LoadFrom date =
        (SELECT DATEADD(day, -10, MAX(d.[Date]))
           FROM dwh.FactDailyPrice f
           JOIN dwh.DimDate d ON d.DateKey = f.DateKey);
    IF @LoadFrom IS NULL OR @LoadFrom < @Start SET @LoadFrom = @Start;

    INSERT INTO dwh.EtlLog ([Status], LoadFrom) VALUES ('Running', @LoadFrom);

    SELECT CAST(SCOPE_IDENTITY() AS int)       AS RunId,
           CONVERT(varchar(10), @LoadFrom, 23) AS LoadFrom;
END
GO

/* Last job and OnError handler: close the run as 'Success' or 'Failed' */
CREATE OR ALTER PROCEDURE dwh.usp_EtlFinish
    @RunId  int,
    @Status varchar(20)
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE dwh.EtlLog
       SET [Status] = @Status, EndTime = SYSDATETIME()
     WHERE RunId = @RunId;
END
GO

/* Job 5a: fill the date dimension (inserts only the missing days) */
CREATE OR ALTER PROCEDURE dwh.usp_FillDimDate
    @From date = '1990-01-01',
    @To   date = NULL                        -- default: end of next year
AS
BEGIN
    SET NOCOUNT ON;
    IF @To IS NULL SET @To = DATEFROMPARTS(YEAR(GETDATE()) + 1, 12, 31);

    ;WITH n AS (                             -- numbers 0..N generated from a system view
        SELECT TOP (DATEDIFF(day, @From, @To) + 1)
               ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1 AS i
        FROM sys.all_objects a CROSS JOIN sys.all_objects b
    ), d AS (
        SELECT DATEADD(day, i, @From) AS dt FROM n
    ), x AS (
        -- 1900-01-01 was a Monday, so this weekday number does not depend on DATEFIRST
        SELECT dt, DATEDIFF(day, '19000101', dt) % 7 + 1 AS wd FROM d
    )
    INSERT INTO dwh.DimDate (DateKey, [Date], [Year], [Quarter], [Month], MonthName, YearMonth,
                             MonthStart, WeekDayNo, WeekDayName, IsMonday)
    SELECT  YEAR(dt) * 10000 + MONTH(dt) * 100 + DAY(dt),
            dt,
            YEAR(dt),
            DATEPART(quarter, dt),
            MONTH(dt),
            CHOOSE(MONTH(dt), N'január', N'február', N'március', N'április', N'május', N'június',
                              N'július', N'augusztus', N'szeptember', N'október', N'november', N'december'),
            CONVERT(char(7), dt, 23),
            DATEFROMPARTS(YEAR(dt), MONTH(dt), 1),
            wd,
            CHOOSE(wd, N'hétfő', N'kedd', N'szerda', N'csütörtök', N'péntek', N'szombat', N'vasárnap'),
            CASE WHEN wd = 1 THEN 1 ELSE 0 END
    FROM x
    WHERE NOT EXISTS (SELECT 1 FROM dwh.DimDate dd WHERE dd.[Date] = x.dt);
END
GO

/* Job 6: load new rows into the daily fact table and compute daily returns */
CREATE OR ALTER PROCEDURE dwh.usp_LoadFactDaily
    @RunId int
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @inserted int;

    -- look up the surrogate keys and insert only days that are not loaded yet
    INSERT INTO dwh.FactDailyPrice (DateKey, TickerKey, ClosePrice)
    SELECT d.DateKey, t.TickerKey, MAX(s.ClosePrice)
    FROM stg.StockPrice s
    JOIN dwh.DimDate   d ON d.[Date] = s.PriceDate
    JOIN dwh.DimTicker t ON t.Ticker = s.Ticker
    WHERE s.ClosePrice > 0
      AND NOT EXISTS (SELECT 1 FROM dwh.FactDailyPrice f
                       WHERE f.DateKey = d.DateKey AND f.TickerKey = t.TickerKey)
    GROUP BY d.DateKey, t.TickerKey;
    SET @inserted = @@ROWCOUNT;

    -- daily return compared with the previous trading day (only where it is still missing)
    ;WITH r AS (
        SELECT DailyReturn,
               ClosePrice / NULLIF(LAG(ClosePrice) OVER (PARTITION BY TickerKey ORDER BY DateKey), 0) - 1 AS NewReturn
        FROM dwh.FactDailyPrice
    )
    UPDATE r SET DailyReturn = NewReturn
    WHERE DailyReturn IS NULL AND NewReturn IS NOT NULL;

    -- row counts of this run go to the log
    UPDATE dwh.EtlLog
       SET StockRows = (SELECT COUNT(*) FROM stg.StockPrice),
           GoldRows  = (SELECT COUNT(*) FROM stg.GoldPrice),
           CpiRows   = (SELECT COUNT(*) FROM stg.Cpi),
           DailyRowsInserted = @inserted
     WHERE RunId = @RunId;
END
GO

/* Before job 7: empty the aggregated fact tables (they are fully rebuilt on every run)
   and return the latest CPI value, used as the base of the inflation-adjusted price */
CREATE OR ALTER PROCEDURE dwh.usp_PrepareAggregates
AS
BEGIN
    SET NOCOUNT ON;
    TRUNCATE TABLE dwh.FactWeeklyPrice;
    TRUNCATE TABLE dwh.FactMonthlyPrice;
    TRUNCATE TABLE dwh.FactYearlyPrice;

    SELECT ISNULL((SELECT TOP (1) Cpi FROM stg.Cpi ORDER BY CpiMonth DESC), 1.0) AS CpiBase;
END
GO



/* ETL tests: one result row per test; THROW on any failure so that the SSIS task fails too */
CREATE OR ALTER PROCEDURE dwh.usp_RunTests
    @RunId int = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @t TABLE (TestName nvarchar(200), BadRows int);   -- BadRows = 0 means the test passed

    INSERT @t SELECT N'1. A stage részvénytábla nem üres',
                     CASE WHEN EXISTS (SELECT 1 FROM stg.StockPrice) THEN 0 ELSE 1 END;

    -- every valid stage row must exist in the daily fact table
    INSERT @t SELECT N'2. Minden érvényes stage sor bekerült a napi ténytáblába', COUNT(*)
              FROM stg.StockPrice s
              JOIN dwh.DimTicker t ON t.Ticker = s.Ticker
              WHERE s.ClosePrice > 0
                AND NOT EXISTS (SELECT 1 FROM dwh.FactDailyPrice f
                                 WHERE f.DateKey = YEAR(s.PriceDate) * 10000 + MONTH(s.PriceDate) * 100 + DAY(s.PriceDate)
                                   AND f.TickerKey = t.TickerKey);

    INSERT @t SELECT N'3. Nincs nem pozitív ár a napi ténytáblában', COUNT(*)
              FROM dwh.FactDailyPrice WHERE ClosePrice <= 0;

    INSERT @t SELECT N'4. A heti tábla csak hétfői napokat tartalmaz', COUNT(*)
              FROM dwh.FactWeeklyPrice w JOIN dwh.DimDate d ON d.DateKey = w.DateKey
              WHERE d.IsMonday = 0;

    -- monthly averages calculated by SSIS must match the averages recomputed from the daily data
    INSERT @t SELECT N'5. A havi átlagok egyeznek a napi adatokból számolt átlaggal', COUNT(*)
              FROM dwh.FactMonthlyPrice m
              JOIN (SELECT d.MonthStart, f.TickerKey, AVG(f.ClosePrice) AS AvgClose
                      FROM dwh.FactDailyPrice f JOIN dwh.DimDate d ON d.DateKey = f.DateKey
                     GROUP BY d.MonthStart, f.TickerKey) a
                ON a.MonthStart = m.MonthStart AND a.TickerKey = m.TickerKey
              WHERE ABS(a.AvgClose - m.AvgClose) > 1e-6 * a.AvgClose;

    INSERT @t SELECT N'6. PriceInGold = AvgClose / GoldPrice', COUNT(*)
              FROM dwh.FactMonthlyPrice
              WHERE GoldPrice <= 0 OR ABS(PriceInGold - AvgClose / GoldPrice) > 1e-9 * (AvgClose / GoldPrice);

    INSERT @t SELECT N'7. Éves adatok: Min <= Átlag <= Max', COUNT(*)
              FROM dwh.FactYearlyPrice
              WHERE NOT (MinClose <= AvgClose + 1e-9 AND AvgClose <= MaxClose + 1e-9);

    INSERT @t SELECT N'8. Aranyár: hónaponként egy pozitív érték', COUNT(*)
              FROM (SELECT PriceMonth FROM stg.GoldPrice GROUP BY PriceMonth
                     HAVING COUNT(*) > 1 OR MIN(GoldPrice) <= 0) g;

    IF @RunId IS NULL
        SELECT TestName, BadRows, CASE WHEN BadRows = 0 THEN 'OK' ELSE 'HIBA' END AS Result FROM @t;

    -- on failure: write the failed test names to the log and raise an error
    IF EXISTS (SELECT 1 FROM @t WHERE BadRows > 0)
    BEGIN
        DECLARE @msg nvarchar(4000) =
            N'Sikertelen ETL tesztek: ' + (SELECT STRING_AGG(TestName, N'; ') FROM @t WHERE BadRows > 0);
        IF @RunId IS NOT NULL
            UPDATE dwh.EtlLog SET [Message] = @msg WHERE RunId = @RunId;
        THROW 50001, @msg, 1;
    END
END
GO