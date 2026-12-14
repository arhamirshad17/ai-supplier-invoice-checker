# AI Supplier Invoice Checker

**Catches supplier price rises, wrong totals and duplicate invoices before they get paid. Built with n8n, Postgres (Supabase) and Gemini.**

Supplier invoices arrive by email as PDFs. Someone in accounts has to type them in, compare every price with what was agreed, check the maths and make sure the same invoice isn't paid twice. Small price creep and arithmetic mistakes slip through, and they add up.

This system does that work automatically. AI reads the invoice, plain rules check it, and a person only looks at the invoices that have a real problem.

> 📸 *Screenshots and a demo video are in [`docs/screenshots`](docs/screenshots).*

---

## How it works

```mermaid
flowchart LR
    A[📧 Supplier email<br/>with PDF] --> B[PW-01 Intake<br/>save email + PDF,<br/>skip duplicates]
    B --> C[PW-02 Read<br/>Gemini reads the invoice,<br/>source check against PDF text]
    C --> D[PW-03 Check<br/>price, maths, duplicate,<br/>supplier, unit, currency rules]
    D -->|clean| E[PW-04 Dispatch<br/>CSV export for accounting]
    D -->|problem found| F[👤 Needs review<br/>a person approves or rejects]
    F --> E
    E --> G[(Supabase<br/>Postgres + Storage)]
    H[PW-90 Error alerts] -.watches.-> B & C & D & E
    I[PW-91 Watchdog<br/>every 15 min] -.retries stuck work.-> C & D
```

| Workflow | What it does |
|---|---|
| **PW-01 Intake** | Picks up invoice emails, keeps each PDF attachment, fingerprints the file (SHA-256) so the same invoice is never processed twice, stores it in Supabase Storage. Emails without a usable PDF are logged, not lost. |
| **PW-02 Read** | Sends the PDF to Gemini with a strict JSON schema and gets the header and every line back. Then checks every number against the PDF's own text. |
| **PW-03 Check** | Runs the business rules in SQL: agreed prices, price rises, arithmetic, duplicates, supplier, units and currency. For invoice lines it can't match to a known product, Gemini suggests a match from a shortlist. |
| **PW-04 Dispatch** | Exports clean and approved invoices as CSV for the accounting system, and sends approved emails to suppliers. |
| **PW-90 Error alerts** | Records every failure against the invoice it belongs to and emails an alert when an invoice stops for good. |
| **PW-91 Watchdog** | Every 15 minutes: unlocks work that got stuck, retries what is due and reports problems. |

---

## What makes it reliable

**The AI is double-checked.** After Gemini reads an invoice, every amount it returns (quantities, prices, line totals, subtotal, tax, total) must appear in the PDF's text layer in a normal printed form (`1.187,50`, `1,187.50`, `1187.50`…). Anything that can't be found is flagged for a person. A scanned PDF with no text layer always goes to review.

**The AI can't invent products.** The product matcher only answers with the *number* of a candidate from a shortlist built by the database, or 0 for none. Supplier text is fenced off as data, so instructions hidden in an invoice line are ignored. The matcher only suggests; a person confirms.

**AI reads, rules decide.** Gemini is used only to read the PDF and to suggest product matches. Every check that decides whether an invoice is OK is plain SQL that gives the same answer every time.

**Nothing is processed twice.** Emails are recognised by message ID and files by SHA-256 fingerprint. Each invoice is locked while a step works on it, and the reading (header, lines, flags and log) is saved in a single SQL statement, so a crash can't leave half an invoice behind.

**Failures are contained.** Network calls retry three times. A failure on one invoice is counted on that invoice only; the rest carry on. After repeated failures the invoice stops and an alert email says why.

**Security details:**
- Bank account numbers are stored only as a fingerprint plus the last 4 digits, so a changed bank account can be detected without keeping the number.
- CSV cells that start like a spreadsheet formula (`=`, `+`, `-`, `@`) are escaped, so an export can't run code when opened in Excel.
- PDFs are checked by their real file header, not just their name, and limited to 10 MB.
- **Demo mode:** while `redirect_outbound_to` is set, every outgoing supplier email goes to that address instead, marked as a demo copy.

---

## Try it with the sample invoices

The [`samples`](samples) folder has two invoices from a fictional supplier:

| File | Expected result |
|---|---|
| `sample-invoice-clean.pdf` | Reads cleanly, passes all checks, exported to CSV. |
| `sample-invoice-with-issues.pdf` | Sent to review: circuit breaker price rose from 6,85 to 7,95 (+16%), the total 1.214,75 doesn't match subtotal + VAT (1.191,12), the RCD is a product not seen before, and the breaker is described differently ("16 A single pole"), which the matcher should still recognise. |

The expected results assume your product list and agreed prices in the database match the clean invoice (for example, circuit breaker KT-CB16 at 6,85).

---

## Tech stack

- **n8n**: workflow orchestration (6 workflows)
- **Supabase**: Postgres for data and business rules, Storage for PDFs and CSV exports
- **Google Gemini API**: invoice reading (PDF → structured JSON) and product matching
- **IMAP / SMTP**: receiving invoices and sending alerts

---

## Setup

1. **Database:** run [`database/schema.sql`](database) in the Supabase SQL editor. It creates the `pw` schema (tables, functions and settings).
2. **Storage:** create two private buckets in Supabase Storage: `pw-invoices` and `pw-exports`.
3. **Import the workflows:** in n8n, import each file from [`workflows`](workflows).
4. **Credentials:** create these in n8n and select them in the nodes:
   - `PW Postgres`: your Supabase Postgres connection
   - `PW Supabase Storage`: Header Auth, `Authorization: Bearer <service key>`
   - `Gemini API`: Header Auth, `x-goog-api-key: <your key>`
   - `IMAP account` and `SMTP account`: the invoices mailbox
5. **Replace the placeholders:** `YOUR_PROJECT.supabase.co` with your Supabase project URL and `you@example.com` with your sending address.
6. **Link the workflows:** the *Execute Workflow* nodes point to workflow IDs. After import, select PW-02 and PW-03 in them, and set **PW-90 Error alerts** as the error workflow in each workflow's settings.
7. **Settings:** set `alert_to` and, for testing, `redirect_outbound_to` in `pw.settings`.
8. Activate **PW-01**, **PW-04** and **PW-91**.

---

## Author

Built by **Arham Irshad**, AI automation engineer. I build n8n and AI agent systems that remove repetitive work from business operations.

📫 Open to automation projects. Reach me through my [GitHub profile](https://github.com/arhamirshad17).
