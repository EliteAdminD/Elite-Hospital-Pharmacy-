# Elite Pharmacy Cashier

Arabic (RTL) pharmacy cashier: shifts, sales, returns, closing with cash/visa count, daily totals, and an audit log.
Frontend = one static page (`index.html`). Backend = Supabase (Postgres + Auth). Hosting = GitHub Pages.

## Folder
| File | What it is |
|---|---|
| `index.html` | The whole app. Edit in VS Code or any text editor. |
| `config.js` | Your Supabase URL + publishable key. The only file to change for a new project. |
| `supabase/01...05_*.sql` | The database, run in number order, each once. |
| `supabase/99_setup_accounts_ERASES_DATA.sql` | Makes Dr. Eslam manager and Dina admin, sets their passwords. **Wipes all shifts, sales and the audit log.** Use only before going live. |

## Set up from scratch (about 30 minutes)
1. **Supabase**: create a new project. Project Settings -> API: copy the Project URL and the publishable key into `config.js`.
2. **Database**: SQL Editor -> New query. Paste and Run each file in order: `01`, `02`, `03`, `04`, `05`. Every one should say Success.
3. **Auth settings**: Authentication -> Sign In / Providers -> Email: *Allow new users to sign up* ON, *Confirm email* OFF.
4. **Test locally**: open `index.html` (VS Code Live Server, or double-click). Sign up with usernames `dr.eslam` and `dina` (lowercase) and your real emails.
5. **Make them manager/admin**: edit the two passwords in `99_...sql` if you want different ones, then run it. Log in as `dina`.
6. **Try it**: open a shift, add a sale, return part of it, close with a count, look at the اليومي and التدقيق tabs.
7. **GitHub Pages**: new Public repository -> upload everything in this folder (keep `index.html` and `config.js` at the top level) -> Settings -> Pages -> Branch `main`, `/ (root)` -> Save. Your link is `https://USERNAME.github.io/REPO/`.
8. **Tell Supabase the link**: Authentication -> URL Configuration -> Site URL = that link, and add it under Redirect URLs.
9. **Friends/staff**: they open the link -> "مستخدم جديد؟ إنشاء حساب". You (Dina) open الموظفون and tap تفعيل.

## Rules built in
- Roles: manager (Dr. Eslam) and admin (Dina) have equal powers; pharmacists see only الخزنة and الشيفتات.
- The person who opens a shift holds the drawer (المسؤول عن الخزنة) and is the one who closes and counts it. Manager/admin can close any shift, or close it without a count.
- Returns must point to one sale, cannot exceed what is left of it (cash vs cash, visa vs visa), and are recorded in the current open shift. Pharmacists: today's sales only. Manager/admin: any past day.
- Edits, deletions and returns are written to a tamper-evident audit log that only manager/admin can read.

## Before real use
- Run `99_...sql` once more to erase test data, and change the starter passwords.
- Reset-by-email needs custom SMTP in Supabase (Project Settings -> Authentication -> SMTP) and the hosted link as Site URL.
- Never put a `service_role`/secret key in `config.js`. The publishable key is safe to be public.
