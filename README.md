# Deye Solar Analytics Dashboard (iPhone & Web)

Auto-updating DeyeCloud solar dashboard deployed to **GitHub Pages** every day at **08:00 AM (Asia/Bangkok)** via GitHub Actions — works even when your PC is turned off, and can be added to your **iPhone Home Screen** via Safari.

## Quick Setup (5 minutes)

1. **Create a GitHub repository** (e.g. `deye-solar-dashboard`) at https://github.com/new.
2. **Add Repository Secrets** (`Settings → Secrets and variables → Actions → New repository secret`):
   - `DEYE_APP_ID`
   - `DEYE_APP_SECRET`
   - `DEYE_EMAIL`
   - `DEYE_PASSWORD`
3. **Enable GitHub Pages** (`Settings → Pages → Build and deployment → Source: GitHub Actions`).
4. **Push this folder to GitHub** and run **Actions → Update Deye Solar Dashboard → Run workflow**.
5. **Open on iPhone:** Visit `https://<your-username>.github.io/<repo-name>/` in **Safari** → tap **Share** → **Add to Home Screen**.
