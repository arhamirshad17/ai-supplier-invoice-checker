# Database

`schema.sql` creates the `pw` schema in Postgres (Supabase): tables for messages, documents, invoices, invoice lines, flags, events and settings, plus the functions the workflows call (`check_invoice`, `finish_check`, `save_suggestion`, `claim_exports`, `export_rows`, `mark_exported`, `claim_outbound`, `mark_sent`, `record_error`, `record_item_error`, `watchdog`, `bank_fingerprint`).

Most of the business rules live here, not in n8n, so every check gives the same answer every time and can be tested directly in SQL.
