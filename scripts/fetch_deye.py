#!/usr/bin/env python3
"""
DeyeCloud -> Static HTML Dashboard Builder (Zero external dependencies).
Designed for GitHub Actions + GitHub Pages (and runs locally with Python 3.8+).

Required env vars (set as GitHub Repository Secrets):
  DEYE_APP_ID
  DEYE_APP_SECRET
  DEYE_PASSWORD
  DEYE_EMAIL (or DEYE_MOBILE + DEYE_COUNTRY_CODE)
Optional env vars:
  DEYE_DATA_CENTER (default: eu)
  DEYE_STATION_ID  (default: 62132570)
"""

import hashlib
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone

BKK_TZ = timezone(timedelta(hours=7))

DC_MAP = {
    "eu": "https://eu1-developer.deyecloud.com",
    "am": "https://us1-developer.deyecloud.com",
    "india": "https://india-developer.deyecloud.com",
}


def sha256_hex(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest().lower()


def post_json(url: str, body: dict, token: str = None) -> dict:
    data = json.dumps(body).encode("utf-8")
    headers = {"Content-Type": "application/json", "Accept": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, data=data, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        err_body = e.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"HTTP {e.code} on {url}: {err_body}") from e


def main() -> None:
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    template_path = os.path.join(repo_root, "dashboard_template.html")
    out_dir = os.path.join(repo_root, "dist")
    os.makedirs(out_dir, exist_ok=True)
    out_html = os.path.join(out_dir, "index.html")
    out_csv = os.path.join(out_dir, "deye_history.csv")

    app_id = os.environ.get("DEYE_APP_ID", "").strip()
    app_secret = os.environ.get("DEYE_APP_SECRET", "").strip()
    password = os.environ.get("DEYE_PASSWORD", "").strip()
    email = os.environ.get("DEYE_EMAIL", "").strip()
    mobile = os.environ.get("DEYE_MOBILE", "").strip()
    country_code = os.environ.get("DEYE_COUNTRY_CODE", "66").strip()
    dc = os.environ.get("DEYE_DATA_CENTER", "eu").strip().lower() or "eu"
    station_id = int(os.environ.get("DEYE_STATION_ID", "62132570").strip() or "62132570")

    if not (app_id and app_secret and password and (email or mobile)):
        raise SystemExit("Missing required DEYE_* environment variables / GitHub Secrets.")

    base_url = DC_MAP.get(dc)
    if not base_url:
        raise SystemExit(f"Unsupported DEYE_DATA_CENTER: {dc}")

    # 1. Authenticate
    token_body = {"appSecret": app_secret, "password": sha256_hex(password)}
    if email:
        token_body["email"] = email
    else:
        token_body["mobile"] = mobile
        token_body["countryCode"] = country_code

    tok_resp = post_json(
        f"{base_url}/v1.0/account/token?appId={urllib.parse.quote(app_id)}",
        token_body,
    )
    token = tok_resp.get("accessToken")
    if not token:
        raise RuntimeError(f"Authentication failed: code={tok_resp.get('code')} msg={tok_resp.get('msg')}")
    print(f"Authenticated with DeyeCloud ({dc}).")

    # 2. Station info, live snapshot & device SN
    st_list = post_json(f"{base_url}/v1.0/station/list", {"page": 1, "size": 20}, token)
    st_info = next(
        (s for s in (st_list.get("stationList") or []) if int(s.get("id", -1)) == station_id),
        {},
    )
    station_name = st_info.get("name") or f"Station {station_id}"
    installed_cap = float(st_info.get("installedCapacity") or 10.0)

    latest = post_json(f"{base_url}/v1.0/station/latest", {"stationId": station_id}, token)
    dev_resp = post_json(
        f"{base_url}/v1.0/station/device",
        {"stationIds": [station_id], "page": 1, "size": 20},
        token,
    )
    inv_dev = next(
        (d for d in (dev_resp.get("deviceListItems") or []) if d.get("deviceType") == "INVERTER"),
        None,
    )
    inverter_sn = inv_dev.get("deviceSn", "") if inv_dev else ""

    # 3. Inverter configs (best-effort)
    cfg_tou = cfg_bat = cfg_sys = None
    if inverter_sn:
        for name, ep in [("tou", "config/tou"), ("bat", "config/battery"), ("sys", "config/system")]:
            try:
                res = post_json(f"{base_url}/v1.0/{ep}", {"deviceSn": inverter_sn}, token)
                if name == "tou":
                    cfg_tou = res
                elif name == "bat":
                    cfg_bat = res
                else:
                    cfg_sys = res
            except Exception as exc:
                print(f"Warning: {ep} failed: {exc}", file=sys.stderr)

    # 4. Daily history for last 4 calendar months in <=25-day chunks
    now_bkk = datetime.now(BKK_TZ)
    today = now_bkk.date()
    # First day of (current month - 3)
    y, m = today.year, today.month - 3
    while m <= 0:
        m += 12
        y -= 1
    start_date = today.replace(year=y, month=m, day=1)
    end_limit = today + timedelta(days=1)

    all_items = {}
    cursor = start_date
    while cursor < end_limit:
        chunk_end = min(cursor + timedelta(days=25), end_limit)
        s_str = cursor.strftime("%Y-%m-%d")
        e_str = chunk_end.strftime("%Y-%m-%d")
        print(f"Fetching daily history: {s_str} .. {e_str}")
        hist = post_json(
            f"{base_url}/v1.0/station/history",
            {
                "stationId": station_id,
                "granularity": 2,
                "startAt": s_str,
                "endAt": e_str,
            },
            token,
        )
        for r in hist.get("stationDataItems") or []:
            yr, mo, dy = int(r["year"]), int(r["month"]), int(r["day"])
            dt = datetime(yr, mo, dy).date()
            d_str = dt.strftime("%Y-%m-%d")
            gen = float(r.get("generationValue") or 0.0)
            cons = float(r.get("consumptionValue") or 0.0)
            grid = float(r.get("purchaseValue") or 0.0)
            exp = float(r.get("gridValue") or 0.0)
            chg = float(r.get("chargeValue") or 0.0)
            dis = float(r.get("dischargeValue") or 0.0)
            fph = float(r.get("fullPowerHours") or 0.0)
            if fph <= 0 and installed_cap > 0:
                fph = gen / installed_cap
            to_batt = min(gen, chg)
            to_load = max(0.0, gen - to_batt - exp)
            solar_sup = max(0.0, cons - grid)
            ss = round((solar_sup / cons) * 100.0, 1) if cons > 0 else 0.0
            # Match JS/PowerShell DayOfWeek: 0=Sun..6=Sat
            dow = (dt.weekday() + 1) % 7

            all_items[d_str] = {
                "date": d_str,
                "month": dt.strftime("%Y-%m"),
                "dow": dow,
                "cons": round(cons, 2),
                "gen": round(gen, 2),
                "chg": round(chg, 2),
                "dis": round(dis, 2),
                "grid": round(grid, 2),
                "export": round(exp, 2),
                "toLoad": round(to_load, 2),
                "toBatt": round(to_batt, 2),
                "fph": round(fph, 2),
                "solarSup": round(solar_sup, 2),
                "selfSuff": ss,
                "partial": dt == today,
            }
        cursor = chunk_end

    days_sorted = [all_items[k] for k in sorted(all_items.keys())]
    print(f"Collected {len(days_sorted)} daily records.")

    # 5. Write CSV (UTF-8 BOM)
    csv_lines = [
        "date,month,generation_kWh,consumption_kWh,gridPurchase_kWh,batteryCharge_kWh,batteryDischarge_kWh,fullPowerHours,selfSufficiency_pct"
    ]
    for d in days_sorted:
        csv_lines.append(
            f"{d['date']},{d['month']},{d['gen']},{d['cons']},{d['grid']},{d['chg']},{d['dis']},{d['fph']},{d['selfSuff']}"
        )
    with open(out_csv, "w", encoding="utf-8-sig", newline="\n") as fp:
        fp.write("\n".join(csv_lines) + "\n")

    # 6. Build static HTML
    payload = {
        "meta": {
            "stationId": station_id,
            "stationName": station_name,
            "installedCapacity": installed_cap,
            "inverterSn": inverter_sn,
            "updatedAt": now_bkk.strftime("%Y-%m-%d %H:%M:%S +07:00"),
        },
        "latest": {
            "generationPower": latest.get("generationPower"),
            "consumptionPower": latest.get("consumptionPower"),
            "wirePower": latest.get("wirePower"),
            "gridPower": latest.get("gridPower"),
            "batterySOC": latest.get("batterySOC"),
        },
        "configSystem": cfg_sys,
        "configBattery": cfg_bat,
        "configTou": cfg_tou,
        "days": days_sorted,
    }

    with open(template_path, "r", encoding="utf-8") as fp:
        tpl = fp.read()
    final_html = tpl.replace("/*__DEYE_PAYLOAD__*/", json.dumps(payload, ensure_ascii=False, separators=(",", ":")))
    with open(out_html, "w", encoding="utf-8") as fp:
        fp.write(final_html)

    print(f"Generated {out_html} and {out_csv}")


if __name__ == "__main__":
    main()
