IF DB_ID('GoldStockDW') IS NULL
    CREATE DATABASE GoldStockDW;
GO
USE GoldStockDW;
GO

IF SCHEMA_ID('stg') IS NULL EXEC('CREATE SCHEMA stg');
IF SCHEMA_ID('dwh') IS NULL EXEC('CREATE SCHEMA dwh');
GO

-- Stock prices from the API: ticker + date + closing price
DROP TABLE IF EXISTS stg.StockPrice;
CREATE TABLE stg.StockPrice (
    Ticker      varchar(20)  NOT NULL,
    PriceDate   date         NOT NULL,
    ClosePrice  float        NULL,
    LoadTime    datetime2(0) NOT NULL DEFAULT SYSDATETIME()
);

-- Monthly gold price from GOLD_MONTHLY.csv
DROP TABLE IF EXISTS stg.GoldPrice;
CREATE TABLE stg.GoldPrice (
    PriceMonth  date  NOT NULL,
    GoldPrice   float NOT NULL
);

-- Monthly inflation (CPI) from CPIAUCSL.csv
DROP TABLE IF EXISTS stg.Cpi;
CREATE TABLE stg.Cpi (
    CpiMonth    date  NOT NULL,
    Cpi         float NOT NULL
);
GO

USE GoldStockDW;
GO

-- Drop in reverse dependency order: fact tables first (created in part 3), then dimensions
DROP TABLE IF EXISTS dwh.FactDailyPrice;
DROP TABLE IF EXISTS dwh.FactWeeklyPrice;
DROP TABLE IF EXISTS dwh.FactMonthlyPrice;
DROP TABLE IF EXISTS dwh.FactYearlyPrice;
DROP TABLE IF EXISTS dwh.DimTicker;
DROP TABLE IF EXISTS dwh.DimDate;
GO

-- Date dimension: one row per calendar day
CREATE TABLE dwh.DimDate (
    DateKey      int          NOT NULL PRIMARY KEY,  -- yyyymmdd, e.g. 20250411
    [Date]       date         NOT NULL UNIQUE,
    [Year]       smallint     NOT NULL,
    [Quarter]    tinyint      NOT NULL,
    [Month]      tinyint      NOT NULL,
    MonthName    nvarchar(20) NOT NULL,              -- Hungarian month name
    YearMonth    char(7)      NOT NULL,              -- e.g. '2025-04'
    MonthStart   date         NOT NULL,              -- first day of the month
    WeekDayNo    tinyint      NOT NULL,              -- 1 = Monday ... 7 = Sunday
    WeekDayName  nvarchar(20) NOT NULL,
    IsMonday     bit          NOT NULL
);

-- Ticker dimension: one row per instrument
CREATE TABLE dwh.DimTicker (
    TickerKey   int IDENTITY(1,1) NOT NULL PRIMARY KEY,  -- surrogate key
    Ticker      varchar(20)   NOT NULL UNIQUE,           -- natural key, e.g. 'XLK'
    TickerName  nvarchar(100) NOT NULL,
    Category    nvarchar(30)  NOT NULL,                  -- Index / Szektor / Ország / Arany / Egyéb
    Region      nvarchar(50)  NOT NULL
);
GO

-- Master data for the tracked tickers
INSERT INTO dwh.DimTicker (Ticker, TickerName, Category, Region) VALUES
('^GSPC', N'S&P 500',                           N'Index',   N'USA'),
('XLK',   N'Technológia (XLK)',                 N'Szektor', N'USA'),
('XLF',   N'Pénzügy (XLF)',                     N'Szektor', N'USA'),
('XLP',   N'Alapvető fogyasztási cikkek (XLP)', N'Szektor', N'USA'),
('GDX',   N'Aranybányászok (GDX)',              N'Arany',   N'Globális'),
('GLD',   N'Arany ETF (GLD)',                   N'Arany',   N'Globális'),
('EWG',   N'Németország (EWG)',                 N'Ország',  N'Németország'),
('EWJ',   N'Japán (EWJ)',                       N'Ország',  N'Japán');
GO

USE GoldStockDW;
GO

-- Daily close prices (grain: one row per trading day per ticker)
CREATE TABLE dwh.FactDailyPrice (
    DateKey     int   NOT NULL REFERENCES dwh.DimDate(DateKey),
    TickerKey   int   NOT NULL REFERENCES dwh.DimTicker(TickerKey),
    ClosePrice  float NOT NULL,
    DailyReturn float NULL,                       -- close / previous close - 1
    CONSTRAINT PK_FactDailyPrice PRIMARY KEY (DateKey, TickerKey)
);

-- Weekly prices (grain: one Monday per ticker)
CREATE TABLE dwh.FactWeeklyPrice (
    DateKey     int   NOT NULL REFERENCES dwh.DimDate(DateKey),
    TickerKey   int   NOT NULL REFERENCES dwh.DimTicker(TickerKey),
    ClosePrice  float NOT NULL,
    CONSTRAINT PK_FactWeeklyPrice PRIMARY KEY (DateKey, TickerKey)
);

-- Monthly averages joined with gold price and inflation (grain: one month per ticker)
CREATE TABLE dwh.FactMonthlyPrice (
    MonthStart  date  NOT NULL,                   -- first day of the month
    TickerKey   int   NOT NULL REFERENCES dwh.DimTicker(TickerKey),
    AvgClose    float NOT NULL,                   -- monthly average close (USD)
    GoldPrice   float NOT NULL,                   -- monthly gold price (USD per troy ounce)
    PriceInGold float NOT NULL,                   -- AvgClose / GoldPrice: price measured in ounces of gold
    Cpi         float NULL,                       -- consumer price index of the month
    RealPrice   float NULL,                       -- inflation-adjusted price in latest-month dollars
    CONSTRAINT PK_FactMonthlyPrice PRIMARY KEY (MonthStart, TickerKey)
);

-- Yearly statistics (grain: one year per ticker)
CREATE TABLE dwh.FactYearlyPrice (
    [Year]      smallint NOT NULL,
    TickerKey   int      NOT NULL REFERENCES dwh.DimTicker(TickerKey),
    AvgClose    float    NOT NULL,
    MinClose    float    NOT NULL,
    MaxClose    float    NOT NULL,
    CONSTRAINT PK_FactYearlyPrice PRIMARY KEY ([Year], TickerKey)
);
GO

-- ETL run log: one row per package execution
DROP TABLE IF EXISTS dwh.EtlLog;
CREATE TABLE dwh.EtlLog (
    RunId             int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    StartTime         datetime2(0)   NOT NULL DEFAULT SYSDATETIME(),
    EndTime           datetime2(0)   NULL,
    [Status]          varchar(20)    NOT NULL,   -- Running / Success / Failed
    LoadFrom          date           NULL,       -- first day requested from the API
    StockRows         int            NULL,
    GoldRows          int            NULL,
    CpiRows           int            NULL,
    DailyRowsInserted int            NULL,
    [Message]         nvarchar(4000) NULL        -- error text if a test fails
);
GO

USE GoldStockDW;
GO

-- Input of the Python analysis: S&P 500 monthly average and gold price (exported to CSV by SSIS)
CREATE OR ALTER VIEW dwh.vUsaAndGold AS
SELECT  m.MonthStart AS [Date],
        m.GoldPrice  AS Gold,
        m.AvgClose   AS Usa
FROM dwh.FactMonthlyPrice m
JOIN dwh.DimTicker t ON t.TickerKey = m.TickerKey
WHERE t.Ticker = '^GSPC';
GO

-- Yearly return per ticker: last close of the year / first close of the year - 1 (Power BI)
CREATE OR ALTER VIEW dwh.vYearlyReturn AS
WITH x AS (
    SELECT d.[Year], f.TickerKey, f.ClosePrice,
           ROW_NUMBER() OVER (PARTITION BY d.[Year], f.TickerKey ORDER BY d.[Date])      AS rnFirst,
           ROW_NUMBER() OVER (PARTITION BY d.[Year], f.TickerKey ORDER BY d.[Date] DESC) AS rnLast
    FROM dwh.FactDailyPrice f
    JOIN dwh.DimDate d ON d.DateKey = f.DateKey
)
SELECT [Year], TickerKey,
       MAX(CASE WHEN rnFirst = 1 THEN ClosePrice END) AS FirstClose,
       MAX(CASE WHEN rnLast  = 1 THEN ClosePrice END) AS LastClose,
       MAX(CASE WHEN rnLast  = 1 THEN ClosePrice END)
         / NULLIF(MAX(CASE WHEN rnFirst = 1 THEN ClosePrice END), 0) - 1 AS YearlyReturn
FROM x
GROUP BY [Year], TickerKey;
GO

-- Monthly returns of each ticker and of gold (Power BI correlation matrix and drill-through page)
CREATE OR ALTER VIEW dwh.vMonthlyReturns AS
SELECT  m.MonthStart, m.TickerKey,
        m.AvgClose  / NULLIF(LAG(m.AvgClose)  OVER (PARTITION BY m.TickerKey ORDER BY m.MonthStart), 0) - 1 AS StockReturn,
        m.GoldPrice / NULLIF(LAG(m.GoldPrice) OVER (PARTITION BY m.TickerKey ORDER BY m.MonthStart), 0) - 1 AS GoldReturn
FROM dwh.FactMonthlyPrice m;
GO