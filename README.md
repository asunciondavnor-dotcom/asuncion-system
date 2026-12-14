# Enhancing Supply Management Using Natural Language Processing

The Municipality of Asuncion Supply & Property Management System is a web-based application for procurement planning, purchasing, inspection, acceptance, and inventory. It keeps source records linked across the workflow and uses Natural Language Processing (NLP) to compare approved purchase requests and purchase orders for human review.

[Open the hosted system](https://asuncion-frontend-ten.vercel.app/login)

## Features and modules

| Module | What it does |
| --- | --- |
| Admin Dashboard | Shows the procurement pipeline, document statuses, pending reviews, monthly activity, verification outcomes, and inventory trends. |
| Inventory Item Source and PPMP Intake | Imports reusable workbook items, extracts fields from uploaded documents, records source details, and routes confirmed items to DBM, NON-DBM, or LIB planning. |
| Project Procurement Management Plan (PPMP) | Creates, reviews, approves, and prints plans using confirmed source items. |
| Annual Procurement Plan (APP) | Creates and reviews annual plans from approved PPMPs. |
| Purchase Requests (PR) | Creates requests from approved APPs and supports review, approval, and printing. |
| Abstract of Quotations (AOQ) | Evaluates supplier quotations independently, compares offers, saves the selected supplier, and supports review and approval. |
| Purchase Orders (PO) | Creates a purchase order from the approved AOQ, checks the supplier and item details, and records final PO approval before NLP verification. |
| PR–PO Review | Compares approved requests and orders, shows model assessments and source checks, saves human review, and requires separate relationship approval for receiving. |
| Inspection and Acceptance (IAR/AIR) | Records delivery quantities and inspection findings. A separate authorized user confirms acceptance and posts accepted stock. |
| Inventory Management | Displays available quantities, stock alerts, transaction history, and linked source documents. |
| Reports | Shows procurement and inventory totals and provides document filters and CSV downloads. |
| Real-Time Notifications | Displays role-relevant activity and updates unread badges while the workspace remains open. Users can mark a notice read or unread. |
| User Accounts and Roles | Lets Admin create and manage Staff and Inspector accounts. Branded email delivers temporary credentials and a verification code. A permanent password is required on first sign-in. |
| My Account and Password Recovery | Supports profile and photo updates, password changes, and recovery through an expiring emailed code. |
| Activity Logs and Audit Trail | Lets Admin view, search, filter, and export activity by user, role, module, date, reference, and status. |
| Authorized Signatories | Lets Admin maintain signatories and assign them to document signing fields. |

Admin manages users, signatories, audit logs, reports, and authorized reviews. Staff prepares and reviews procurement records and can confirm acceptance when authorized. Inspectors confirm source items and record delivery findings. The project team provides designated evaluator accounts through a private channel.

## Technologies and system requirements

- Browser interface: HTML, CSS, JavaScript, and Jinja templates.
- Application: Python 3.11, Flask, and Waitress.
- Data and document processing: Supabase PostgreSQL, Psycopg, OpenPyXL, PyMuPDF, Pillow, and Tesseract.
- NLP: scikit-learn and the model dependencies in [backend/requirements.txt](backend/requirements.txt).
- Hosting and email: Vercel, Render, and Brevo transactional email.

Hosted use requires a computer with a current browser and an internet connection. Local use also requires Git, Python 3.11 with pip, and a provisioned PostgreSQL instance on a loopback address. Install the PostgreSQL command-line client for database verification and Tesseract to extract text from scanned documents. Full local workflow and NLP evaluation require the matching database release configuration and model files from the project team.

## Installation

Run in PowerShell.

~~~powershell
git clone https://github.com/asunciondavnor-dotcom/asuncion-system.git
Set-Location asuncion-system
py -3.11 -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r backend\requirements.txt
~~~

## Database setup

1. Use a dedicated loopback evaluation database. Obtain the matching evaluation database restore or provisioning package, restricted application login, and session issuance key from the project team. Use a database from the same release as the application.
2. For schema review or fresh baseline work, use an isolated Supabase PostgreSQL instance with an empty public schema and its standard database roles. The versioned SQL lives in [deploy/supabase](deploy/supabase/). Load the isolated database owner's connection string into the PowerShell variable `$asuncionSchemaDsn`, then run the baseline and its read-only verifier from the repository root.

   ~~~powershell
   psql --dbname "$asuncionSchemaDsn" --set ON_ERROR_STOP=1 --file deploy/supabase/20261121014345_asuncion_baseline.sql
   psql --dbname "$asuncionSchemaDsn" --set ON_ERROR_STOP=1 --file deploy/supabase/verify_empty_baseline.sql
   ~~~

3. The verifier should report “empty baseline security checks passed.” Use the matching release provisioning package to complete operational migrations, session issuance, restricted runtime permissions, and sample accounts. Several SQL files in this repository describe deployment-specific changes. The published baseline and verifier alone do not provision a working sign-in environment.
4. Set the application connection to the provisioned runtime login. From the repository root, check the session contract before signing in.

   ~~~powershell
   Push-Location backend
   ..\.venv\Scripts\python.exe -m flask --app app check-auth-sessions --confirm-database-target
   Pop-Location
   ~~~

## Environment configuration

Set variables in the PowerShell session that starts Flask. See [.env.example](.env.example) for names and defaults. The application reads process environment variables.

| Variable | Purpose |
| --- | --- |
| PSMS_ENV | Set to local for loopback development. |
| SUPABASE_DB_URL | PostgreSQL connection for the provisioned application login. |
| PSMS_SECRET_KEY | Persistent, random Flask secret for the evaluation installation. |
| PSMS_SESSION_ISSUANCE_KEY | Private 64-character hexadecimal key matching the provisioned database session contract. |
| PSMS_ACCOUNT_OTP_ENABLED and PSMS_EMAIL_RECOVERY_ENABLED | Keep disabled by default. Enable the relevant feature only with the approved test email configuration. |
| BREVO_API_KEY, BREVO_SENDER_EMAIL, and BREVO_SENDER_NAME | Brevo credentials and sender settings for test email delivery. |
| PSMS_RECOVERY_ORIGIN | Origin used for password recovery when email recovery is enabled. |

Keep connection strings, private keys, and account credentials outside source control.

## Run locally

~~~powershell
Set-Location backend
..\.venv\Scripts\python.exe app.py
~~~

Open [the local sign-in page](http://127.0.0.1:5000/login) and use a designated account in the evaluation database. The [hosted sign-in page](https://asuncion-frontend-ten.vercel.app/login) is the entry point for the deployed build. Deployment configuration is documented in the [Render setup notes](deploy/render-layout.md) and [Vercel routing file](vercel.json).

## Development team

Christian Cubio, Arman Jr. M. Baghocan, and Faith Honey Lou Miranda. BSIT 4B, Davao del Norte State College.
