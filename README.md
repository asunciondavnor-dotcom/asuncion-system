# Enhancing Supply Management Using Natural Language Processing

The Municipality of Asuncion Supply & Property Management System manages procurement planning, purchase requests, supplier quotations, purchase orders, receiving, and inventory. Its NLP workflow compares a purchase order with its approved purchase request and presents the result to authorized reviewers.

[Live sign-in](https://asuncion-frontend-ten.vercel.app/login)

## Evaluator access

Use designated evaluator accounts issued privately by the project team. Sign in with a username and password. An Admin can issue Staff and Inspector accounts through User Management. For first sign-in, use the temporary password and setup code sent to the registered Gmail address, then choose a permanent password.

| Role | Work to demonstrate |
| --- | --- |
| Admin | Dashboard analytics, employee onboarding, reports, Authorized Signatories, and Activity Logs with search and filters. |
| Staff | Capture procurement sources, prepare procurement documents, complete authorized reviews and approvals, and accept an inspected delivery into inventory. |
| Inspector | Confirm extracted source items and record inspection of delivered items. |

## Application layout

- `frontend/` holds Jinja templates, browser scripts, styles, and public assets.
- `backend/` holds the Flask application, account and session logic, document extraction, and NLP verification.
- `deploy/supabase/` holds versioned PostgreSQL migrations.
- `vercel.json` configures the Vercel web entrypoint. Vercel forwards application requests to Render. Render hosts Flask, Supabase hosts PostgreSQL, and Brevo sends transactional email.

## Features

- Dashboard analytics show procurement activity, document status, pending reviews, and inventory. Chart hover details show values for the selected category.
- Inventory Item Source and PPMP Intake support reusable workbook items and extracted source records. Inspector confirmation makes reviewed items available to the DBM, NON-DBM, and LIB planning workspaces.
- Approved project procurement plans feed the annual procurement plan and purchase requests. Staff prepare the abstract of quotations independently, then use the approved selection to prepare the purchase order.
- PR–PO Review saves the NLP comparison and lets authorized users confirm the document relationship and complete final approval.
- Inspection and Acceptance records the delivered quantities and separates Inspector confirmation from authorized acceptance. Acceptance posts stock to Inventory Management.
- Reports support procurement and inventory review and CSV export. Authorized Signatories assigns signing fields. Activity Logs give Admins searchable records with role, action, status, and date filters.
- User Management delivers temporary credentials and requires email verification and a permanent password before application access. My Account manages profile details and password changes. Forgot Password uses an emailed code.
- The notification bell shows role-relevant activity and updates the unread count while the workspace remains open. The inbox supports read and unread states.

The application uses Python, Flask, Jinja, JavaScript, PostgreSQL, OpenPyXL, PyMuPDF, Tesseract, and Brevo. A current desktop browser and internet connection are sufficient for hosted access.

## Local setup

Use Python 3.11 and an isolated PostgreSQL database with the application's schema, restricted database login, session configuration, and any NLP model artifacts needed for evaluation. The project team provisions the database and test accounts. Consult the deployment notes and reviewed migration history before setting up a new database.

Run from the repository root in PowerShell.

```powershell
py -3.11 -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r backend\requirements.txt
```

Set the process environment using [.env.example](.env.example) as a reference. Use a loopback PostgreSQL URL and a persistent random `PSMS_SECRET_KEY`. Set `PSMS_SESSION_ISSUANCE_KEY` to the private value matching the provisioned database. Keep these values outside source control. Set the email options and approved test sender only when testing email delivery. Install Tesseract for scanned-document OCR if the evaluation covers that workflow.

```powershell
Set-Location backend
..\.venv\Scripts\python.exe app.py
```

Open `http://127.0.0.1:5000/login`. Exercise onboarding using a designated test inbox and exercise procurement using evaluation records in the isolated database.

## Deployment references

- [Render build layout](deploy/render-layout.md)
- [Versioned database migrations](deploy/supabase/)
- [Vercel routing](vercel.json)

## Development team

Christian Cubio, Arman Jr. M. Baghocan, and Faith Honey Lou Miranda. BSIT 4B, Davao del Norte State College.
