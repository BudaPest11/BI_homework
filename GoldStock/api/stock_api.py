"""
Local REST API that serves daily stock prices from Yahoo Finance (via yfinance).

Start:  python stock_api.py   ->  http://127.0.0.1:5000
Endpoints:
    GET /api/v1/health
    GET /api/v1/prices?ticker=XLK&start=2000-01-01[&end=2025-12-31]
        -> [{"date": "2000-01-03", "close": 33.12}, ...]
"""
import shutil
from datetime import date

import certifi
import yfinance as yf
from curl_cffi import requests as curl_requests
from flask import Flask, jsonify, request

# curl (used by yfinance) cannot read a CA file from a path with non-ASCII characters
# (e.g. C:\Users\Péter\...), so copy the certificate bundle to an ASCII-only folder
CA_FILE = r"C:\Users\Public\cacert.pem"
shutil.copyfile(certifi.where(), CA_FILE)

app = Flask(__name__)


@app.get("/api/v1/health")
def health():
    # simple check that the server is running
    return jsonify(status="ok", today=date.today().isoformat())


@app.get("/api/v1/prices")
def prices():
    ticker = request.args.get("ticker", "").strip()
    start = request.args.get("start", "2000-01-01")
    end = request.args.get("end")  # optional, exclusive upper bound

    # validate the query parameters
    if not ticker:
        return jsonify(error="The 'ticker' parameter is required."), 400
    try:
        date.fromisoformat(start)
        if end:
            date.fromisoformat(end)
    except ValueError:
        return jsonify(error="Dates must be in YYYY-MM-DD format."), 400

    # download daily prices; auto_adjust=True corrects for dividends and splits
    try:
        session = curl_requests.Session(impersonate="chrome", verify=CA_FILE)
        df = yf.Ticker(ticker, session=session).history(
            start=start, end=end, interval="1d", auto_adjust=True)
    except Exception as ex:  # network error, unknown ticker, etc.
        return jsonify(error=f"yfinance error: {ex}"), 502

    # keep only date + close, skip missing values (NaN != NaN)
    rows = [
        {"date": idx.strftime("%Y-%m-%d"), "close": round(float(close), 6)}
        for idx, close in df["Close"].items()
        if close == close
    ] if not df.empty else []

    app.logger.info("%s: %d rows from %s", ticker, len(rows), start)
    return jsonify(rows)


if __name__ == "__main__":
    app.run(host="127.0.0.1", port=5000)