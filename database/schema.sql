--
-- PostgreSQL database dump
--

\restrict sNOSjTWBVUU2mhVl4pH2COlMsj96U4ioAZwNrcuJhbKhh09sXv1DviXjVmvg8Zg

-- Dumped from database version 17.12
-- Dumped by pg_dump version 17.12 (Debian 17.12-1.pgdg13+1)

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: pw; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA pw;


--
-- Name: SCHEMA pw; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA pw IS 'Price watch: supplier invoice price checks (demo, invented data only)';


--
-- Name: accept_baselines(uuid); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.accept_baselines(p_invoice uuid) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_count integer := 0;
  r record;
begin
  perform pw.require_reviewer();
  for r in
    select l.id from pw.invoice_lines l
     where l.invoice_id = p_invoice and l.price_status = 'no_reference' and l.price_base is not null
       and not exists (select 1 from pw.flags f
                        where f.line_id = l.id and f.check_name = 'currency' and f.resolved_at is null)
     order by l.line_no
  loop
    perform pw.accept_price(r.id, 'baseline confirmed for the whole invoice');
    v_count := v_count + 1;
  end loop;
  return v_count;
end;
$$;


--
-- Name: accept_price(uuid, text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.accept_price(p_line uuid, p_note text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid  uuid := pw.require_reviewer();
  l      pw.invoice_lines%rowtype;
  i      pw.invoices%rowtype;
  v_next date;
  v_decision text;
begin
  select * into l from pw.invoice_lines where id = p_line for update;
  if not found then raise exception 'Line % not found', p_line; end if;
  select * into i from pw.invoices where id = l.invoice_id for update;

  if l.product_id is null or l.price_base is null then
    raise exception 'Line % has no matched item or no calculated price', l.line_no;
  end if;
  if i.supplier_id is null or i.invoice_date is null or i.currency is null then
    raise exception 'The invoice needs a supplier, date and currency first';
  end if;
  if l.price_status is not null and l.price_status <> 'no_reference' then
    raise exception 'Line % has status %, nothing to accept', l.line_no, l.price_status;
  end if;
  if exists (select 1 from pw.price_references
              where supplier_id = i.supplier_id and product_id = l.product_id
                and currency = i.currency and valid_from = i.invoice_date) then
    raise exception 'A reference price starting on % already exists for this item', i.invoice_date;
  end if;

  v_decision := case when l.ref_price_base is null then 'baseline' else 'accepted' end;

  select min(valid_from) into v_next
    from pw.price_references
   where supplier_id = i.supplier_id and product_id = l.product_id
     and currency = i.currency and valid_from > i.invoice_date;

  update pw.price_references
     set valid_to = i.invoice_date - 1
   where supplier_id = i.supplier_id and product_id = l.product_id and currency = i.currency
     and valid_from < i.invoice_date and (valid_to is null or valid_to >= i.invoice_date);

  insert into pw.price_references (supplier_id, product_id, price_base, currency, valid_from, valid_to, source, created_by)
  values (i.supplier_id, l.product_id, l.price_base, i.currency, i.invoice_date, v_next - 1, 'accepted', v_uid);

  insert into pw.price_events (invoice_id, line_id, supplier_id, product_id, decision,
                               old_price_base, new_price_base, currency, impact, decided_by)
  values (i.id, l.id, i.supplier_id, l.product_id, v_decision,
          l.ref_price_base, l.price_base, i.currency, l.impact, v_uid);

  update pw.invoice_lines set price_status = 'accepted' where id = l.id;

  update pw.flags
     set resolved_by = v_uid, resolved_at = now(), resolution = v_decision
   where line_id = l.id and check_name = 'price' and resolved_at is null;

  insert into pw.reviews (invoice_id, line_id, reviewer, action, detail)
  values (i.id, l.id, v_uid, 'accept_price',
          jsonb_build_object('decision', v_decision, 'old', l.ref_price_base, 'new', l.price_base, 'note', p_note));

  return jsonb_build_object('line', l.line_no, 'decision', v_decision, 'new_reference', l.price_base);
end;
$$;


--
-- Name: add_known_bank_account(uuid, text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.add_known_bank_account(p_supplier uuid, p_raw text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare f record;
begin
  select * into f from pw.bank_fingerprint(p_raw);
  if f.hash is null then raise exception 'That does not look like an IBAN'; end if;
  insert into pw.supplier_bank_accounts (supplier_id, account_hash, last4, confirmed_at)
  values (p_supplier, f.hash, f.last4, now())
  on conflict (supplier_id, account_hash) do update set confirmed_at = coalesce(pw.supplier_bank_accounts.confirmed_at, now());
  return 'ending ' || f.last4;
end;
$$;


--
-- Name: alert_once(text, interval); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.alert_once(p_key text, p_window interval) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if exists (select 1 from pw.events where step = 'alert' and detail->>'key' = p_key and at > now() - p_window) then
    return false;
  end if;
  insert into pw.events (workflow, step, level, detail) values ('PW-90', 'alert', 'info', jsonb_build_object('key', p_key));
  return true;
end;
$$;


--
-- Name: bank_fingerprint(text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.bank_fingerprint(p_raw text) RETURNS TABLE(hash text, last4 text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_norm text; v_key text;
begin
  v_norm := replace(substring(upper(coalesce(p_raw, '')) from '([A-Z]{2}[0-9]{2}(?: ?[A-Z0-9]{1,4}){2,9})'), ' ', '');
  if v_norm is null or length(v_norm) < 12 then return; end if;
  select decrypted_secret into v_key from vault.decrypted_secrets where name = 'pw_bank_hmac_key';
  if v_key is null then raise exception 'The bank fingerprint key is missing from Vault'; end if;
  return query select encode(extensions.hmac(v_norm, v_key, 'sha256'), 'hex'), right(v_norm, 4);
end;
$$;


--
-- Name: candidates_for(text, text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.candidates_for(p_code text, p_description text) RETURNS TABLE(rank integer, product_id uuid, code text, name text, score real)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select (row_number() over (order by s.score desc, p.code))::integer, p.id, p.code, p.name, s.score
    from pw.products p
   cross join lateral (
     select greatest(extensions.similarity(p.code, coalesce(p_code, '')),
                     extensions.similarity(p.name, coalesce(p_description, ''))) as score
   ) s
   where p.active and s.score > 0.1
   order by s.score desc, p.code
   limit 5;
$$;


--
-- Name: check_bank(uuid); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.check_bank(p_invoice uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  i       pw.invoices%rowtype;
  a       pw.supplier_bank_accounts%rowtype;
  v_known text;
begin
  select * into i from pw.invoices where id = p_invoice;
  delete from pw.flags where invoice_id = p_invoice and check_name = 'bank_account' and resolved_at is null;
  if i.supplier_id is null or i.bank_hash is null then return; end if;

  select * into a from pw.supplier_bank_accounts where supplier_id = i.supplier_id and account_hash = i.bank_hash;
  if not found then
    insert into pw.supplier_bank_accounts (supplier_id, account_hash, last4)
    values (i.supplier_id, i.bank_hash, i.bank_last4) returning * into a;
  end if;
  update pw.invoices set bank_account_id = a.id where id = p_invoice;
  if a.confirmed_at is not null then return; end if;

  select string_agg('ending ' || last4, ', ' order by confirmed_at) into v_known
    from pw.supplier_bank_accounts where supplier_id = i.supplier_id and confirmed_at is not null;
  insert into pw.flags (invoice_id, check_name, severity, message)
  values (p_invoice, 'bank_account', 'review',
          case when v_known is not null then
            format('Pay to bank account ending %s, but the confirmed account is %s. Phone the supplier on a number you already have, not one from this invoice or email, before paying.', a.last4, v_known)
          else
            format('First bank account seen for this supplier, ending %s. Phone the supplier on a number you already have to confirm it before paying.', a.last4)
          end);
end;
$$;


--
-- Name: check_invoice(uuid); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.check_invoice(p_invoice uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  i          pw.invoices%rowtype;
  v_sender   text;
  v_supplier uuid;
  v_sup_name text;
  v_by_name  uuid;
  v_by_name_label text;
  v_dup      uuid;
  v_possible uuid;
  v_unmatched jsonb;
begin
  select * into i from pw.invoices where id = p_invoice for update;
  if not found then raise exception 'Invoice % not found', p_invoice; end if;
  if i.status <> 'read' then
    return jsonb_build_object('skipped', true, 'status', i.status);
  end if;

  delete from pw.flags
   where invoice_id = p_invoice and resolved_at is null and check_name in ('supplier', 'duplicate');

  -- Supplier: decided by the sender's address only. The printed name can only raise a doubt.
  select lower(from_addr) into v_sender from pw.messages where id = i.message_id;
  select sc.supplier_id, s.name into v_supplier, v_sup_name
    from pw.supplier_contacts sc join pw.suppliers s on s.id = sc.supplier_id
   where lower(sc.email) = v_sender and s.active;

  select s.id, s.name into v_by_name, v_by_name_label
    from pw.suppliers s
   where s.active and i.supplier_name_read is not null
     and extensions.similarity(s.name, i.supplier_name_read) >= 0.4
   order by extensions.similarity(s.name, i.supplier_name_read) desc
   limit 1;

  if v_supplier is null then
    insert into pw.flags (invoice_id, check_name, severity, message)
    values (p_invoice, 'supplier', 'review',
            format('Sender %s is not a known supplier contact%s', coalesce(v_sender, '(unknown)'),
                   case when v_by_name is not null then format('; the invoice names %s', v_by_name_label) else '' end));
  elsif i.supplier_name_read is not null and (v_by_name is null or v_by_name <> v_supplier) then
    insert into pw.flags (invoice_id, check_name, severity, message)
    values (p_invoice, 'supplier', 'review',
            format('The sender belongs to %s, but the invoice names %s', v_sup_name, i.supplier_name_read));
  end if;

  -- Duplicates (only once the supplier is known).
  if v_supplier is not null then
    if i.invoice_number is null then
      insert into pw.flags (invoice_id, check_name, severity, message)
      values (p_invoice, 'duplicate', 'review', 'The invoice has no invoice number, so repeats cannot be detected');
    else
      select id into v_dup from pw.invoices
       where supplier_id = v_supplier and invoice_number = i.invoice_number
         and id <> p_invoice and duplicate_of is null
       order by created_at limit 1;
      if v_dup is not null then
        insert into pw.flags (invoice_id, check_name, severity, message)
        values (p_invoice, 'duplicate', 'review',
                format('Invoice number %s from this supplier was already received', i.invoice_number));
      end if;
    end if;
    if v_dup is null and i.invoice_date is not null and i.total is not null then
      select id into v_possible from pw.invoices
       where supplier_id = v_supplier and invoice_date = i.invoice_date and total = i.total
         and id <> p_invoice and duplicate_of is null
       limit 1;
      if v_possible is not null then
        insert into pw.flags (invoice_id, check_name, severity, message)
        values (p_invoice, 'duplicate', 'review',
                'Another invoice from this supplier has the same date and total');
      end if;
    end if;
  end if;

  -- Supplier and duplicate link are set in one update, so the unique invoice number rule holds.
  update pw.invoices set supplier_id = v_supplier, duplicate_of = v_dup where id = p_invoice;

  -- Price checks need a known supplier; without one there is nothing to compare with.
  if v_supplier is not null then
    perform pw.check_bank(p_invoice);
    perform pw.run_price_checks(p_invoice);
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'line_id', l.id, 'line_no', l.line_no, 'supplier_code', l.supplier_code,
           'description', l.description,
           'candidates', (select coalesce(jsonb_agg(jsonb_build_object('n', c.rank, 'product_id', c.product_id,
                                                    'code', c.code, 'name', c.name) order by c.rank), '[]'::jsonb)
                            from pw.candidates_for(l.supplier_code, l.description) c))
         order by l.line_no), '[]'::jsonb)
    into v_unmatched
    from pw.invoice_lines l
   where l.invoice_id = p_invoice and l.kind = 'item' and l.product_id is null and v_supplier is not null;

  return jsonb_build_object('skipped', false, 'supplier_known', v_supplier is not null,
                            'duplicate', v_dup is not null, 'unmatched', v_unmatched);
end;
$$;


--
-- Name: claim_exports(); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.claim_exports() RETURNS SETOF uuid
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  update pw.invoices i
     set locked_at = now()
   where i.id in (
     select c.id from pw.invoices c
      where (c.status = 'reviewed'
             or (c.status = 'clean' and coalesce((select (value #>> '{}')::boolean from pw.settings where key = 'auto_export'), false)))
        and c.duplicate_of is null
        and (c.locked_at is null or c.locked_at < now() - interval '10 minutes')
        and not exists (select 1 from pw.exports e where e.invoice_id = c.id and e.kind = 'csv')
      order by c.created_at
      limit 10
      for update skip locked)
  returning i.id;
$$;


--
-- Name: claim_outbound(); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.claim_outbound() RETURNS TABLE(message_id uuid, invoice_id uuid, to_addr text, subject text, body text, redirect_to text)
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  with c as (
    update pw.outbound_messages o set status = 'sending', claimed_at = now()
     where o.id in (select q.id from pw.outbound_messages q where q.status = 'queued'
                     order by q.approved_at limit 5 for update skip locked)
    returning o.id, o.invoice_id, o.to_addr, o.subject, o.body)
  select c.id, c.invoice_id, c.to_addr, c.subject, c.body,
         (select value #>> '{}' from pw.settings where key = 'redirect_outbound_to')
    from c;
$$;


--
-- Name: confirm_bank_account(uuid, text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.confirm_bank_account(p_invoice uuid, p_note text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid := pw.require_reviewer();
  i     pw.invoices%rowtype;
begin
  if coalesce(trim(p_note), '') = '' then raise exception 'Say how you confirmed it, for example who you phoned'; end if;
  select * into i from pw.invoices where id = p_invoice for update;
  if not found or i.status <> 'needs_review' then raise exception 'The invoice is not waiting for review'; end if;
  if i.bank_account_id is null then raise exception 'The invoice has no bank account to confirm'; end if;
  update pw.supplier_bank_accounts set confirmed_by = v_uid, confirmed_at = now()
   where id = i.bank_account_id and confirmed_at is null;
  update pw.flags set resolved_by = v_uid, resolved_at = now(), resolution = p_note
   where invoice_id = p_invoice and check_name = 'bank_account' and resolved_at is null;
  insert into pw.reviews (invoice_id, reviewer, action, detail)
  values (p_invoice, v_uid, 'confirm_bank_account', jsonb_build_object('note', p_note, 'last4', i.bank_last4));
end;
$$;


--
-- Name: confirm_item(uuid, uuid); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.confirm_item(p_line uuid, p_product uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid := pw.require_reviewer();
  l     pw.invoice_lines%rowtype;
  v_sup uuid;
begin
  select * into l from pw.invoice_lines where id = p_line for update;
  if not found then raise exception 'Line % not found', p_line; end if;
  select supplier_id into v_sup from pw.invoices where id = l.invoice_id;
  if v_sup is null then raise exception 'The invoice has no supplier yet'; end if;
  if coalesce(pw.norm_code(l.supplier_code), '') = '' then
    raise exception 'Line % has no supplier code to remember', l.line_no;
  end if;
  if not exists (select 1 from pw.products where id = p_product and active) then
    raise exception 'Product % not found or inactive', p_product;
  end if;

  insert into pw.supplier_items (supplier_id, supplier_code_norm, product_id, source, confirmed_by)
  values (v_sup, pw.norm_code(l.supplier_code), p_product, 'click', v_uid)
  on conflict (supplier_id, supplier_code_norm)
  do update set product_id = excluded.product_id, source = 'click',
                confirmed_by = excluded.confirmed_by, confirmed_at = now();

  update pw.invoice_lines
     set product_id = p_product, match_method = 'click', price_status = null
   where id = l.id;

  insert into pw.reviews (invoice_id, line_id, reviewer, action, detail)
  values (l.invoice_id, l.id, v_uid, 'confirm_item',
          jsonb_build_object('supplier_code', l.supplier_code, 'product', p_product));

  return pw.run_price_checks(l.invoice_id);
end;
$$;


--
-- Name: export_rows(uuid); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.export_rows(p_invoice uuid) RETURNS TABLE(invoice_id uuid, invoice_number text, invoice_date text, supplier text, currency text, line_no integer, kind text, supplier_code text, product_code text, description text, quantity numeric, unit text, unit_price numeric, price_per numeric, line_total numeric, price_status text, subtotal numeric, tax_total numeric, total numeric)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select i.id, i.invoice_number, to_char(i.invoice_date, 'YYYY-MM-DD'), s.name, i.currency::text,
         l.line_no, l.kind, l.supplier_code, p.code, l.description,
         l.quantity, l.unit, l.unit_price, l.price_per, l.line_total,
         l.price_status, i.subtotal, i.tax_total, i.total
    from pw.invoices i
    join pw.invoice_lines l on l.invoice_id = i.id
    left join pw.products p on p.id = l.product_id
    left join pw.suppliers s on s.id = i.supplier_id
   where i.id = p_invoice
   order by l.line_no;
$$;


--
-- Name: fail_attempt(uuid, text, text, text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.fail_attempt(p_invoice uuid, p_message text, p_workflow text, p_execution text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  i     pw.invoices%rowtype;
  v_max integer := coalesce(pw.setting_numeric('max_attempts'), 3)::integer;
  v_at  timestamptz;
begin
  select * into i from pw.invoices where id = p_invoice for update;
  if not found or i.status not in ('received', 'read') then
    insert into pw.events (invoice_id, workflow, step, level, detail, n8n_execution_id)
    values (case when found then p_invoice end, p_workflow, 'error', 'error',
            jsonb_build_object('message', left(p_message, 500), 'note', 'invoice was not in progress'), p_execution);
    return jsonb_build_object('invoice_id', p_invoice, 'failed', false, 'in_progress', false);
  end if;

  if i.attempts >= v_max then
    update pw.invoices
       set status = 'failed', failed_at_status = i.status, locked_at = null, next_retry_at = null,
           last_error = left(p_message, 500)
     where id = p_invoice;
    insert into pw.events (invoice_id, workflow, step, level, detail, n8n_execution_id)
    values (p_invoice, p_workflow, 'failed', 'error',
            jsonb_build_object('message', left(p_message, 500), 'attempts', i.attempts, 'stage', i.status), p_execution);
    return jsonb_build_object('invoice_id', p_invoice, 'invoice_number', i.invoice_number, 'label', pw.invoice_label(p_invoice), 'failed', true,
                              'in_progress', true, 'attempts', i.attempts, 'stage', i.status);
  end if;

  -- Wait 5, 10, 20 ... minutes before the next try.
  v_at := now() + interval '5 minutes' * power(2, greatest(i.attempts - 1, 0));
  update pw.invoices set locked_at = null, next_retry_at = v_at, last_error = left(p_message, 500)
   where id = p_invoice;
  insert into pw.events (invoice_id, workflow, step, level, detail, n8n_execution_id)
  values (p_invoice, p_workflow, 'attempt_failed', 'warn',
          jsonb_build_object('message', left(p_message, 500), 'attempts', i.attempts, 'retry_at', v_at), p_execution);
  return jsonb_build_object('invoice_id', p_invoice, 'invoice_number', i.invoice_number, 'label', pw.invoice_label(p_invoice), 'failed', false,
                            'in_progress', true, 'attempts', i.attempts, 'retry_at', v_at);
end;
$$;


--
-- Name: finish_check(uuid, text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.finish_check(p_invoice uuid, p_execution text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_review integer; v_info integer; v_status text; v_impact numeric;
begin
  select count(*) filter (where severity = 'review'), count(*) filter (where severity = 'info')
    into v_review, v_info
    from pw.flags where invoice_id = p_invoice and resolved_at is null;
  v_status := case when v_review > 0 then 'needs_review' else 'clean' end;

  update pw.invoices set status = v_status, locked_at = null, last_error = null
   where id = p_invoice and status = 'read';
  if not found then
    return jsonb_build_object('updated', false);
  end if;

  select coalesce(sum(impact), 0) into v_impact
    from pw.invoice_lines where invoice_id = p_invoice and impact > 0 and price_status is null;

  insert into pw.events (invoice_id, workflow, step, detail, n8n_execution_id)
  values (p_invoice, 'PW-03', 'checked',
          jsonb_build_object('status', v_status, 'review_flags', v_review, 'info_flags', v_info, 'rise_impact', v_impact),
          p_execution);
  return jsonb_build_object('updated', true, 'status', v_status, 'review_flags', v_review,
                            'info_flags', v_info, 'rise_impact', v_impact);
end;
$$;


--
-- Name: invoice_label(uuid); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.invoice_label(p_invoice uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(i.invoice_number,
                  'from ' || coalesce(m.from_addr, 'an unknown sender') || ', received '
                  || to_char(coalesce(m.received_at, i.created_at) at time zone 'UTC', 'DD Mon YYYY HH24:MI') || ' UTC')
    from pw.invoices i left join pw.messages m on m.id = i.message_id
   where i.id = p_invoice;
$$;


--
-- Name: is_reviewer(); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.is_reviewer() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (select 1 from pw.reviewers where user_id = auth.uid());
$$;


--
-- Name: item_candidates(uuid); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.item_candidates(p_line uuid) RETURNS TABLE(rank integer, product_id uuid, code text, name text, score real)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select c.* from pw.invoice_lines l
   cross join lateral pw.candidates_for(l.supplier_code, l.description) c
   where l.id = p_line;
$$;


--
-- Name: mark_exported(uuid, text, text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.mark_exported(p_invoice uuid, p_path text, p_execution text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  insert into pw.exports (kind, invoice_id, storage_path) values ('csv', p_invoice, p_path)
  on conflict (invoice_id) where kind = 'csv' do nothing;
  update pw.invoices set status = 'exported', locked_at = null
   where id = p_invoice and status in ('clean', 'reviewed');
  if not found then return 'not changed'; end if;
  insert into pw.events (invoice_id, workflow, step, detail, n8n_execution_id)
  values (p_invoice, 'PW-04', 'exported', jsonb_build_object('path', p_path), p_execution);
  return 'exported';
end;
$$;


--
-- Name: mark_sent(uuid, text, text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.mark_sent(p_message uuid, p_actually_to text, p_execution text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_invoice uuid;
begin
  update pw.outbound_messages set status = 'sent', sent_at = now(), last_error = null
   where id = p_message and status = 'sending'
  returning invoice_id into v_invoice;
  if not found then return 'not changed'; end if;
  insert into pw.events (invoice_id, workflow, step, detail, n8n_execution_id)
  values (v_invoice, 'PW-04', 'email_sent', jsonb_build_object('message', p_message, 'to', p_actually_to), p_execution);
  return 'sent';
end;
$$;


--
-- Name: match_lines(uuid); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.match_lines(p_invoice uuid) RETURNS integer
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_supplier uuid;
  v_left     integer;
begin
  select supplier_id into v_supplier from pw.invoices where id = p_invoice;

  if v_supplier is not null then
    update pw.invoice_lines l
       set product_id = si.product_id, match_method = 'supplier_item'
      from pw.supplier_items si
     where l.invoice_id = p_invoice and l.kind = 'item' and l.product_id is null
       and si.supplier_id = v_supplier
       and si.supplier_code_norm = pw.norm_code(l.supplier_code);
  end if;

  update pw.invoice_lines l
     set product_id = p.id, match_method = 'own_code'
    from pw.products p
   where l.invoice_id = p_invoice and l.kind = 'item' and l.product_id is null
     and pw.norm_code(p.code) = pw.norm_code(l.supplier_code)
     and p.active;

  select count(*) into v_left
    from pw.invoice_lines
   where invoice_id = p_invoice and kind = 'item' and product_id is null;
  return v_left;
end;
$$;


--
-- Name: norm_code(text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.norm_code(p text) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select upper(regexp_replace(coalesce(p, ''), '[\s-]', '', 'g'));
$$;


--
-- Name: queue_dispute(uuid, uuid[]); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.queue_dispute(p_invoice uuid, p_lines uuid[]) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid   uuid := pw.require_reviewer();
  i       pw.invoices%rowtype;
  v_sup   text;
  v_to    text;
  v_body  text := '';
  v_id    uuid;
  v_n     integer := 0;
  r       record;
begin
  select * into i from pw.invoices where id = p_invoice for update;
  if not found then raise exception 'Invoice % not found', p_invoice; end if;
  select name into v_sup from pw.suppliers where id = i.supplier_id;
  select email into v_to from pw.supplier_contacts where supplier_id = i.supplier_id order by created_at limit 1;
  if v_to is null then raise exception 'The supplier has no contact email'; end if;

  for r in
    select l.*, p.code, p.base_uom
      from pw.invoice_lines l join pw.products p on p.id = l.product_id
     where l.invoice_id = p_invoice and l.id = any (p_lines)
       and l.price_status is null and l.delta_pct > 0
       and exists (select 1 from pw.flags f where f.line_id = l.id and f.check_name = 'price'
                     and f.severity = 'review' and f.resolved_at is null)
     order by l.line_no
  loop
    v_n := v_n + 1;
    v_body := v_body || format(E'- Line %s, %s %s: invoiced %s per %s, agreed %s per %s, quantity %s, difference %s %s\n',
                r.line_no, r.code, coalesce(r.description, ''), round(r.price_base, 4), r.base_uom,
                round(r.ref_price_base, 4), r.base_uom, round(r.qty_base, 2), round(r.impact, 2), i.currency);

    update pw.invoice_lines set price_status = 'disputed' where id = r.id;
    insert into pw.price_events (invoice_id, line_id, supplier_id, product_id, decision,
                                 old_price_base, new_price_base, currency, impact, decided_by)
    values (i.id, r.id, i.supplier_id, r.product_id, 'disputed',
            r.ref_price_base, r.price_base, i.currency, r.impact, v_uid);
    update pw.flags set resolved_by = v_uid, resolved_at = now(), resolution = 'disputed'
     where line_id = r.id and check_name = 'price' and resolved_at is null;
  end loop;

  if v_n = 0 then
    raise exception 'None of the chosen lines has an open price rise to dispute';
  end if;

  insert into pw.outbound_messages (invoice_id, kind, to_addr, subject, body, approved_by)
  values (i.id, 'dispute', v_to,
          format('Price query: invoice %s', coalesce(i.invoice_number, '(no number)')),
          format(E'Dear %s,\n\nThank you for invoice %s dated %s. These prices differ from the prices we agreed:\n\n%s\nPlease confirm the correct prices or send a credit note.\n\nKind regards,\nAccounts payable',
                 coalesce(v_sup, 'supplier'), coalesce(i.invoice_number, '(no number)'),
                 coalesce(i.invoice_date::text, '(no date)'), v_body),
          v_uid)
  returning id into v_id;

  insert into pw.reviews (invoice_id, reviewer, action, detail)
  values (i.id, v_uid, 'queue_dispute', jsonb_build_object('lines', v_n, 'message', v_id));
  return v_id;
end;
$$;


--
-- Name: record_error(text, text, text, text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.record_error(p_workflow text, p_node text, p_message text, p_execution text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_inv uuid;
  v_msg text := left(coalesce(p_node, '?') || ': ' || coalesce(p_message, 'unknown error'), 500);
  r     jsonb;
begin
  select invoice_id into v_inv from pw.events
   where n8n_execution_id = p_execution and step = 'claimed' and p_execution is not null
   order by at desc limit 1;
  if v_inv is not null then
    r := pw.fail_attempt(v_inv, v_msg, p_workflow, p_execution);
    return r || jsonb_build_object('alert', (r->>'failed')::boolean, 'message', v_msg);
  end if;
  insert into pw.events (workflow, step, level, detail, n8n_execution_id)
  values (coalesce(p_workflow, '?'), 'error', 'error', jsonb_build_object('node', p_node, 'message', v_msg), p_execution);
  return jsonb_build_object('invoice_id', null, 'message', v_msg,
                            'alert', pw.alert_once('error:' || coalesce(p_workflow, '?') || ':' || coalesce(p_node, '?'), interval '1 hour'));
end;
$$;


--
-- Name: record_item_error(uuid, text, text, text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.record_item_error(p_invoice uuid, p_workflow text, p_message text, p_execution text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare r jsonb;
begin
  r := pw.fail_attempt(p_invoice, left(coalesce(p_message, 'unknown error'), 500), p_workflow, p_execution);
  return r || jsonb_build_object('alert', coalesce((r->>'failed')::boolean, false),
                                 'message', left(coalesce(p_message, 'unknown error'), 500));
end;
$$;


--
-- Name: reject_invoice(uuid, text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.reject_invoice(p_invoice uuid, p_note text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_uid uuid := pw.require_reviewer();
begin
  if coalesce(trim(p_note), '') = '' then raise exception 'A reason is required'; end if;
  update pw.invoices set status = 'rejected', locked_at = null
   where id = p_invoice and status in ('needs_review', 'clean', 'failed');
  if not found then raise exception 'This invoice cannot be rejected in its current status'; end if;
  insert into pw.reviews (invoice_id, reviewer, action, detail)
  values (p_invoice, v_uid, 'reject_invoice', jsonb_build_object('note', p_note));
end;
$$;


--
-- Name: require_reviewer(); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.require_reviewer() RETURNS uuid
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v uuid := auth.uid();
begin
  if v is null or not exists (select 1 from pw.reviewers where user_id = v) then
    raise exception 'Only a listed reviewer can do this' using errcode = '42501';
  end if;
  return v;
end;
$$;


--
-- Name: resolve_flag(uuid, text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.resolve_flag(p_flag uuid, p_note text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid := pw.require_reviewer();
  f     pw.flags%rowtype;
begin
  if coalesce(trim(p_note), '') = '' then raise exception 'A note is required'; end if;
  select * into f from pw.flags where id = p_flag for update;
  if not found then raise exception 'Flag % not found', p_flag; end if;
  if f.resolved_at is not null then raise exception 'This flag is already resolved'; end if;
  if f.check_name = 'bank_account' then
    raise exception 'Use confirm_bank_account after phoning the supplier, or reject the invoice';
  end if;
  if f.check_name = 'price' and f.severity = 'review' then
    raise exception 'Use accept_price or queue_dispute for a price flag';
  end if;
  update pw.flags set resolved_by = v_uid, resolved_at = now(), resolution = p_note where id = p_flag;
  insert into pw.reviews (invoice_id, line_id, reviewer, action, detail)
  values (f.invoice_id, f.line_id, v_uid, 'resolve_flag',
          jsonb_build_object('check', f.check_name, 'note', p_note));
end;
$$;


--
-- Name: resolve_reference(uuid, uuid, date, text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.resolve_reference(p_supplier uuid, p_product uuid, p_date date, p_currency text) RETURNS TABLE(price_base numeric, source text, ref_id uuid)
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select pr.price_base, pr.source, pr.id
    from pw.price_references pr
   where pr.supplier_id = p_supplier
     and pr.product_id  = p_product
     and pr.currency    = p_currency
     and pr.valid_from <= p_date
     and (pr.valid_to is null or pr.valid_to >= p_date)
   order by pr.valid_from desc
   limit 1;
$$;


--
-- Name: retry_invoice(uuid); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.retry_invoice(p_invoice uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_uid uuid := pw.require_reviewer();
begin
  update pw.invoices
     set status = coalesce(failed_at_status, 'received'), failed_at_status = null,
         attempts = 0, next_retry_at = null, locked_at = null, last_error = null
   where id = p_invoice and status = 'failed';
  if not found then raise exception 'Invoice % is not in status failed', p_invoice; end if;
  insert into pw.reviews (invoice_id, reviewer, action) values (p_invoice, v_uid, 'retry_invoice');
end;
$$;


--
-- Name: rise_threshold(uuid, uuid); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.rise_threshold(p_supplier uuid, p_product uuid) RETURNS numeric
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select coalesce(
    (select rise_threshold from pw.products  where id = p_product),
    (select rise_threshold from pw.suppliers where id = p_supplier),
    pw.setting_numeric('rise_threshold'));
$$;


--
-- Name: run_price_checks(uuid); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.run_price_checks(p_invoice uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_inv     pw.invoices%rowtype;
  v_tol     numeric := coalesce(pw.setting_numeric('arithmetic_tolerance'), 0.02);
  v_unmatched integer;
  v_sum     numeric;
begin
  select * into v_inv from pw.invoices where id = p_invoice;
  if not found then
    raise exception 'Invoice % not found', p_invoice;
  end if;

  delete from pw.flags
   where invoice_id = p_invoice and resolved_at is null
     and check_name in ('arithmetic', 'item', 'unit', 'currency', 'price');

  -- Reset calculated columns on lines without a person's decision.
  update pw.invoice_lines
     set price_base = null, qty_base = null, ref_price_base = null, ref_source = null,
         delta_pct = null, impact = null, price_status = null
   where invoice_id = p_invoice
     and (price_status is null or price_status not in ('accepted', 'disputed'));

  -- Arithmetic: each line, then the totals.
  insert into pw.flags (invoice_id, line_id, check_name, severity, message)
  select l.invoice_id, l.id, 'arithmetic', 'review',
         format('Line %s: %s x %s%s = %s, but the invoice says %s',
                l.line_no, l.quantity, l.unit_price,
                case when coalesce(l.price_per, 1) <> 1 then ' / ' || l.price_per else '' end,
                round(l.quantity * l.unit_price / coalesce(l.price_per, 1), 2), l.line_total)
    from pw.invoice_lines l
   where l.invoice_id = p_invoice
     and l.quantity is not null and l.unit_price is not null and l.line_total is not null
     and abs(l.quantity * l.unit_price / coalesce(l.price_per, 1) - l.line_total) > v_tol;

  select sum(line_total) into v_sum
    from pw.invoice_lines where invoice_id = p_invoice and kind <> 'note';

  if v_inv.subtotal is not null and v_sum is not null and abs(v_sum - v_inv.subtotal) > v_tol then
    insert into pw.flags (invoice_id, check_name, severity, message)
    values (p_invoice, 'arithmetic', 'review',
            format('Lines add up to %s, but the subtotal is %s', v_sum, v_inv.subtotal));
  end if;

  if v_inv.subtotal is not null and v_inv.tax_total is not null and v_inv.total is not null
     and abs(v_inv.subtotal + v_inv.tax_total - v_inv.total) > v_tol then
    insert into pw.flags (invoice_id, check_name, severity, message)
    values (p_invoice, 'arithmetic', 'review',
            format('Subtotal %s plus tax %s is %s, but the total is %s',
                   v_inv.subtotal, v_inv.tax_total, v_inv.subtotal + v_inv.tax_total, v_inv.total));
  end if;

  -- Matching steps 1 and 2; anything left needs a person.
  v_unmatched := pw.match_lines(p_invoice);
  insert into pw.flags (invoice_id, line_id, check_name, severity, message)
  select l.invoice_id, l.id, 'item', 'review',
         format('Line %s: supplier code %s has no confirmed match', l.line_no, coalesce(l.supplier_code, '(none)'))
    from pw.invoice_lines l
   where l.invoice_id = p_invoice and l.kind = 'item' and l.product_id is null;

  -- Unit: an invoice unit with no conversion for that product.
  insert into pw.flags (invoice_id, line_id, check_name, severity, message)
  select l.invoice_id, l.id, 'unit', 'review',
         format('Line %s: unit %s has no conversion for %s', l.line_no, coalesce(l.unit, '(none)'), p.code)
    from pw.invoice_lines l
    join pw.products p on p.id = l.product_id
   where l.invoice_id = p_invoice and l.kind = 'item'
     and not exists (select 1 from pw.product_uoms u
                      where u.product_id = l.product_id and u.uom = upper(trim(l.unit)));

  update pw.invoice_lines l
     set price_status = 'not_compared'
   where l.invoice_id = p_invoice and l.kind = 'item' and l.price_status is null
     and (l.product_id is null or l.unit_price is null or l.quantity is null
          or not exists (select 1 from pw.product_uoms u
                          where u.product_id = l.product_id and u.uom = upper(trim(l.unit))));

  -- The comparison itself, for matched lines with a known unit.
  with calc as (
    select l.id,
           l.unit_price / coalesce(l.price_per, 1) / u.factor_to_base as price_base,
           l.quantity * u.factor_to_base                               as qty_base,
           r.price_base as ref_price, r.source as ref_source
      from pw.invoice_lines l
      join pw.product_uoms u on u.product_id = l.product_id and u.uom = upper(trim(l.unit))
      left join lateral pw.resolve_reference(
           v_inv.supplier_id, l.product_id, v_inv.invoice_date, v_inv.currency) r on true
     where l.invoice_id = p_invoice and l.kind = 'item' and l.price_status is null
  )
  update pw.invoice_lines l
     set price_base     = round(c.price_base, 6),
         qty_base       = c.qty_base,
         ref_price_base = c.ref_price,
         ref_source     = c.ref_source,
         delta_pct      = round((c.price_base - c.ref_price) / nullif(c.ref_price, 0), 6),
         impact         = round(c.qty_base * (c.price_base - c.ref_price), 4),
         price_status   = case when c.ref_price is null then 'no_reference' end
    from calc c
   where l.id = c.id;

  -- Currency: no reference in the invoice currency, but one exists in another currency.
  insert into pw.flags (invoice_id, line_id, check_name, severity, message)
  select l.invoice_id, l.id, 'currency', 'review',
         format('Line %s: no %s reference for %s, only in another currency', l.line_no, v_inv.currency, p.code)
    from pw.invoice_lines l
    join pw.products p on p.id = l.product_id
   where l.invoice_id = p_invoice and l.price_status = 'no_reference'
     and exists (select 1 from pw.price_references pr
                  where pr.supplier_id = v_inv.supplier_id and pr.product_id = l.product_id
                    and pr.currency <> v_inv.currency);

  -- New item: nothing to compare with. A person confirms the first price as the baseline.
  insert into pw.flags (invoice_id, line_id, check_name, severity, message)
  select l.invoice_id, l.id, 'price', 'review',
         format('Line %s: %s has no reference price yet; %s per %s would become the baseline',
                l.line_no, p.code, round(l.price_base, 4), p.base_uom)
    from pw.invoice_lines l
    join pw.products p on p.id = l.product_id
   where l.invoice_id = p_invoice and l.price_status = 'no_reference'
     and not exists (select 1 from pw.flags f
                      where f.line_id = l.id and f.check_name = 'currency' and f.resolved_at is null);

  -- Rise above the threshold: needs a decision.
  insert into pw.flags (invoice_id, line_id, check_name, severity, message)
  select l.invoice_id, l.id, 'price', 'review',
         format('Line %s, %s: %s to %s per %s (+%s%%), impact %s %s',
                l.line_no, p.code, round(l.ref_price_base, 4), round(l.price_base, 4), p.base_uom,
                round(l.delta_pct * 100, 1), round(l.impact, 2), v_inv.currency)
    from pw.invoice_lines l
    join pw.products p on p.id = l.product_id
   where l.invoice_id = p_invoice and l.price_status is null and l.delta_pct is not null
     and l.delta_pct > pw.rise_threshold(v_inv.supplier_id, l.product_id);

  -- Fall beyond the threshold: noted, does not block.
  insert into pw.flags (invoice_id, line_id, check_name, severity, message)
  select l.invoice_id, l.id, 'price', 'info',
         format('Line %s, %s: %s to %s per %s (%s%%)',
                l.line_no, p.code, round(l.ref_price_base, 4), round(l.price_base, 4), p.base_uom,
                round(l.delta_pct * 100, 1))
    from pw.invoice_lines l
    join pw.products p on p.id = l.product_id
   where l.invoice_id = p_invoice and l.price_status is null and l.delta_pct is not null
     and l.delta_pct < -pw.rise_threshold(v_inv.supplier_id, l.product_id);

  -- Lines within the threshold (or cheaper) match the agreed price.
  update pw.invoice_lines l
     set price_status = 'agreed'
   where l.invoice_id = p_invoice and l.price_status is null and l.delta_pct is not null
     and l.delta_pct <= pw.rise_threshold(v_inv.supplier_id, l.product_id);

  -- A rebuilt doubt that a reviewer already settled with a note stays settled.
  delete from pw.flags f
   where f.invoice_id = p_invoice and f.resolved_at is null
     and f.check_name in ('arithmetic', 'item', 'unit', 'currency')
     and exists (select 1 from pw.flags g
                  where g.invoice_id = f.invoice_id and g.line_id is not distinct from f.line_id
                    and g.check_name = f.check_name and g.message = f.message
                    and g.resolved_at is not null);

  return jsonb_build_object(
    'lines',          (select count(*) from pw.invoice_lines where invoice_id = p_invoice),
    'unmatched',      v_unmatched,
    'review_flags',   (select count(*) from pw.flags where invoice_id = p_invoice and severity = 'review' and resolved_at is null),
    'info_flags',     (select count(*) from pw.flags where invoice_id = p_invoice and severity = 'info'   and resolved_at is null),
    'rise_impact',    (select coalesce(sum(impact), 0) from pw.invoice_lines
                        where invoice_id = p_invoice and impact > 0 and price_status is null));
end;
$$;


--
-- Name: save_suggestion(uuid, uuid, text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.save_suggestion(p_line uuid, p_product uuid, p_reason text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_code text; v_name text;
begin
  update pw.invoice_lines
     set suggested_product_id = p_product, suggestion_reason = left(p_reason, 500)
   where id = p_line and product_id is null;
  if p_product is not null then
    select code, name into v_code, v_name from pw.products where id = p_product;
    update pw.flags
       set message = message || format('. Suggested: %s, %s', v_code, v_name)
     where line_id = p_line and check_name = 'item' and resolved_at is null
       and message not like '%Suggested:%';
  end if;
end;
$$;


--
-- Name: set_supplier(uuid, uuid, text, boolean); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.set_supplier(p_invoice uuid, p_supplier uuid, p_note text, p_remember_sender boolean DEFAULT false) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid    uuid := pw.require_reviewer();
  i        pw.invoices%rowtype;
  v_sender text;
  v_dup    uuid;
begin
  if coalesce(trim(p_note), '') = '' then raise exception 'A note is required'; end if;
  select * into i from pw.invoices where id = p_invoice for update;
  if not found then raise exception 'Invoice % not found', p_invoice; end if;
  if i.status <> 'needs_review' then raise exception 'The invoice is not waiting for review'; end if;
  if i.supplier_id is not null then raise exception 'The invoice already has a supplier'; end if;
  if not exists (select 1 from pw.suppliers where id = p_supplier and active) then
    raise exception 'Supplier not found or inactive';
  end if;

  select lower(from_addr) into v_sender from pw.messages where id = i.message_id;
  if p_remember_sender then
    if v_sender is null or v_sender not like '%@%' then
      raise exception 'The email has no usable sender address';
    end if;
    if exists (select 1 from pw.supplier_contacts where lower(email) = v_sender) then
      raise exception 'The address % already belongs to a supplier', v_sender;
    end if;
    insert into pw.supplier_contacts (supplier_id, email) values (p_supplier, v_sender);
  end if;

  -- The duplicate check that could not run without a supplier.
  if i.invoice_number is not null then
    select id into v_dup from pw.invoices
     where supplier_id = p_supplier and invoice_number = i.invoice_number
       and id <> p_invoice and duplicate_of is null
     order by created_at limit 1;
  end if;
  update pw.invoices set supplier_id = p_supplier, duplicate_of = v_dup where id = p_invoice;
  if v_dup is not null then
    insert into pw.flags (invoice_id, check_name, severity, message)
    values (p_invoice, 'duplicate', 'review',
            format('Invoice number %s from this supplier was already received', i.invoice_number));
  elsif i.invoice_number is null then
    insert into pw.flags (invoice_id, check_name, severity, message)
    values (p_invoice, 'duplicate', 'review', 'The invoice has no invoice number, so repeats cannot be detected');
  end if;

  update pw.flags set resolved_by = v_uid, resolved_at = now(), resolution = p_note
   where invoice_id = p_invoice and check_name = 'supplier' and resolved_at is null;

  insert into pw.reviews (invoice_id, reviewer, action, detail)
  values (p_invoice, v_uid, 'set_supplier',
          jsonb_build_object('supplier', p_supplier, 'note', p_note,
                             'sender_remembered', p_remember_sender, 'sender', v_sender));

  perform pw.check_bank(p_invoice);
  return pw.run_price_checks(p_invoice);
end;
$$;


--
-- Name: setting_numeric(text); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.setting_numeric(p_key text) RETURNS numeric
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select (value #>> '{}')::numeric from pw.settings where key = p_key;
$$;


--
-- Name: submit_review(uuid); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.submit_review(p_invoice uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid  uuid := pw.require_reviewer();
  v_open integer;
begin
  perform 1 from pw.invoices where id = p_invoice and status = 'needs_review' for update;
  if not found then raise exception 'Invoice % is not waiting for review', p_invoice; end if;
  select count(*) into v_open from pw.flags
   where invoice_id = p_invoice and severity = 'review' and resolved_at is null;
  if v_open > 0 then raise exception '% flag(s) still need a decision', v_open; end if;
  update pw.invoices set status = 'reviewed' where id = p_invoice;
  insert into pw.reviews (invoice_id, reviewer, action) values (p_invoice, v_uid, 'submit_review');
end;
$$;


--
-- Name: touch_updated_at(); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.touch_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  new.updated_at := now();
  return new;
end;
$$;


--
-- Name: watchdog(); Type: FUNCTION; Schema: pw; Owner: -
--

CREATE FUNCTION pw.watchdog() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  r        record;
  j        jsonb;
  v_alerts text[] := '{}';
  v_read   uuid[];
  v_check  uuid[];
  v_n      integer := 0;
begin
  -- Work that started but never finished.
  for r in select id, pw.invoice_label(id) as label from pw.invoices
            where status in ('received', 'read') and locked_at < now() - interval '15 minutes'
            for update skip locked
  loop
    v_n := v_n + 1;
    j := pw.fail_attempt(r.id, 'Did not finish within 15 minutes; n8n may have stopped', 'PW-91', null);
    if (j->>'failed')::boolean then
      v_alerts := v_alerts || format('Invoice %s stopped after %s attempts: did not finish. Open it on the review page and choose Try again or Reject.',
                                     r.label, j->>'attempts');
    end if;
  end loop;

  -- Work that is due: a retry, or a step that was never started.
  select coalesce(array_agg(id order by created_at), '{}') into v_read from (
    select id, created_at from pw.invoices
     where status = 'received' and locked_at is null
       and coalesce(next_retry_at, updated_at + interval '15 minutes') <= now()
     order by created_at limit 10) x;
  select coalesce(array_agg(id order by created_at), '{}') into v_check from (
    select id, created_at from pw.invoices
     where status = 'read' and locked_at is null
       and coalesce(next_retry_at, updated_at + interval '15 minutes') <= now()
     order by created_at limit 10) x;
  -- Not again on the next run if this one is lost.
  update pw.invoices set next_retry_at = now() + interval '15 minutes'
   where id = any (v_read || v_check);

  -- Emails that may or may not have left. Never re-sent automatically.
  for r in update pw.outbound_messages
              set status = 'failed',
                  last_error = 'Unknown whether it was sent. Check the Sent folder of the demo mailbox before sending again.'
            where status = 'sending' and claimed_at < now() - interval '15 minutes'
            returning id, subject
  loop
    v_alerts := v_alerts || format('Email "%s" may not have been sent. Check the Sent folder; it will not be sent again automatically.', r.subject);
  end loop;

  -- Approved but not exported for an hour.
  for r in select i.id, pw.invoice_label(i.id) as label from pw.invoices i
            where i.status = 'reviewed' and i.updated_at < now() - interval '1 hour'
  loop
    if pw.alert_once('export:' || r.id, interval '24 hours') then
      v_alerts := v_alerts || format('Invoice %s was approved over an hour ago but is not exported. Is PW-04 running?',
                                     r.label);
    end if;
  end loop;

  insert into pw.events (workflow, step, level, detail)
  values ('PW-91', 'watchdog', case when cardinality(v_alerts) > 0 then 'warn' else 'info' end,
          jsonb_build_object('stopped', v_n, 'retry_read', cardinality(v_read), 'retry_check', cardinality(v_check),
                             'alerts', cardinality(v_alerts)));
  return jsonb_build_object(
    'retry_read', to_jsonb(v_read), 'retry_check', to_jsonb(v_check),
    'alerts', to_jsonb(v_alerts),
    'waiting_for_a_person', (select count(*) from pw.invoices where status in ('needs_review', 'failed')));
end;
$$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: documents; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.documents (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    message_id uuid NOT NULL,
    storage_path text,
    file_name text,
    sha256 text NOT NULL,
    pages integer,
    bytes integer,
    has_text boolean,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT documents_bytes_check CHECK ((bytes >= 0)),
    CONSTRAINT documents_pages_check CHECK ((pages >= 0)),
    CONSTRAINT documents_sha256_check CHECK ((sha256 ~ '^[0-9a-f]{64}$'::text))
);


--
-- Name: events; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.events (
    id bigint NOT NULL,
    at timestamp with time zone DEFAULT now() NOT NULL,
    invoice_id uuid,
    workflow text NOT NULL,
    step text NOT NULL,
    level text DEFAULT 'info'::text NOT NULL,
    detail jsonb,
    n8n_execution_id text,
    tokens_in integer,
    tokens_out integer,
    CONSTRAINT events_level_check CHECK ((level = ANY (ARRAY['info'::text, 'warn'::text, 'error'::text])))
);


--
-- Name: events_id_seq; Type: SEQUENCE; Schema: pw; Owner: -
--

ALTER TABLE pw.events ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME pw.events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: exports; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.exports (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    kind text NOT NULL,
    invoice_id uuid,
    week_start date,
    storage_path text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT exports_check CHECK ((((kind = 'csv'::text) AND (invoice_id IS NOT NULL)) OR ((kind = 'report'::text) AND (week_start IS NOT NULL)))),
    CONSTRAINT exports_kind_check CHECK ((kind = ANY (ARRAY['csv'::text, 'report'::text])))
);


--
-- Name: flags; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.flags (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    invoice_id uuid NOT NULL,
    line_id uuid,
    check_name text NOT NULL,
    severity text NOT NULL,
    message text NOT NULL,
    resolved_by uuid,
    resolved_at timestamp with time zone,
    resolution text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT flags_check_name_check CHECK ((check_name = ANY (ARRAY['source'::text, 'document'::text, 'size'::text, 'supplier'::text, 'duplicate'::text, 'arithmetic'::text, 'bank_account'::text, 'item'::text, 'unit'::text, 'currency'::text, 'price'::text]))),
    CONSTRAINT flags_severity_check CHECK ((severity = ANY (ARRAY['review'::text, 'info'::text])))
);


--
-- Name: invoice_lines; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.invoice_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    invoice_id uuid NOT NULL,
    line_no integer NOT NULL,
    kind text NOT NULL,
    supplier_code text,
    description text,
    quantity numeric(14,4),
    unit text,
    price_per numeric(14,4),
    unit_price numeric(14,4),
    line_total numeric(14,4),
    product_id uuid,
    match_method text,
    price_base numeric(18,6),
    qty_base numeric(18,6),
    ref_price_base numeric(18,6),
    ref_source text,
    delta_pct numeric(12,6),
    impact numeric(14,4),
    price_status text,
    suggested_product_id uuid,
    suggestion_reason text,
    CONSTRAINT invoice_lines_kind_check CHECK ((kind = ANY (ARRAY['item'::text, 'charge'::text, 'discount'::text, 'note'::text]))),
    CONSTRAINT invoice_lines_line_no_check CHECK ((line_no > 0)),
    CONSTRAINT invoice_lines_match_method_check CHECK ((match_method = ANY (ARRAY['supplier_item'::text, 'own_code'::text, 'similarity'::text, 'ai'::text, 'click'::text]))),
    CONSTRAINT invoice_lines_price_per_check CHECK (((price_per IS NULL) OR (price_per > (0)::numeric))),
    CONSTRAINT invoice_lines_price_status_check CHECK ((price_status = ANY (ARRAY['agreed'::text, 'accepted'::text, 'disputed'::text, 'no_reference'::text, 'not_compared'::text])))
);


--
-- Name: invoices; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.invoices (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    message_id uuid NOT NULL,
    document_id uuid,
    supplier_id uuid,
    status text DEFAULT 'received'::text NOT NULL,
    document_type text,
    invoice_number text,
    invoice_date date,
    currency character(3),
    subtotal numeric(14,4),
    tax_total numeric(14,4),
    total numeric(14,4),
    bank_account_id uuid,
    duplicate_of uuid,
    attempts integer DEFAULT 0 NOT NULL,
    next_retry_at timestamp with time zone,
    locked_at timestamp with time zone,
    last_error text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    supplier_name_read text,
    bank_hash text,
    bank_last4 text,
    failed_at_status text,
    CONSTRAINT invoices_attempts_check CHECK ((attempts >= 0)),
    CONSTRAINT invoices_bank_hash_check CHECK ((bank_hash ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT invoices_bank_last4_check CHECK ((char_length(bank_last4) <= 4)),
    CONSTRAINT invoices_currency_check CHECK (((currency)::text = upper((currency)::text))),
    CONSTRAINT invoices_document_type_check CHECK ((document_type = ANY (ARRAY['invoice'::text, 'credit_note'::text, 'statement'::text, 'other'::text]))),
    CONSTRAINT invoices_failed_at_status_check CHECK ((failed_at_status = ANY (ARRAY['received'::text, 'read'::text]))),
    CONSTRAINT invoices_status_check CHECK ((status = ANY (ARRAY['received'::text, 'read'::text, 'not_an_invoice'::text, 'needs_review'::text, 'clean'::text, 'reviewed'::text, 'exported'::text, 'failed'::text, 'rejected'::text])))
);


--
-- Name: messages; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.messages (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    message_id text NOT NULL,
    from_addr text,
    subject text,
    received_at timestamp with time zone,
    body_text text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: outbound_messages; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.outbound_messages (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    invoice_id uuid NOT NULL,
    kind text NOT NULL,
    to_addr text NOT NULL,
    subject text NOT NULL,
    body text NOT NULL,
    status text DEFAULT 'queued'::text NOT NULL,
    approved_by uuid NOT NULL,
    approved_at timestamp with time zone DEFAULT now() NOT NULL,
    sent_at timestamp with time zone,
    last_error text,
    claimed_at timestamp with time zone,
    CONSTRAINT outbound_messages_kind_check CHECK ((kind = 'dispute'::text)),
    CONSTRAINT outbound_messages_status_check CHECK ((status = ANY (ARRAY['queued'::text, 'sending'::text, 'sent'::text, 'failed'::text])))
);


--
-- Name: price_events; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.price_events (
    id bigint NOT NULL,
    invoice_id uuid NOT NULL,
    line_id uuid NOT NULL,
    supplier_id uuid NOT NULL,
    product_id uuid NOT NULL,
    decision text NOT NULL,
    old_price_base numeric(18,6),
    new_price_base numeric(18,6) NOT NULL,
    currency character(3) NOT NULL,
    impact numeric(14,4),
    decided_by uuid NOT NULL,
    decided_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT price_events_decision_check CHECK ((decision = ANY (ARRAY['accepted'::text, 'disputed'::text, 'baseline'::text])))
);


--
-- Name: price_events_id_seq; Type: SEQUENCE; Schema: pw; Owner: -
--

ALTER TABLE pw.price_events ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME pw.price_events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: price_references; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.price_references (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    supplier_id uuid NOT NULL,
    product_id uuid NOT NULL,
    price_base numeric(18,6) NOT NULL,
    currency character(3) NOT NULL,
    valid_from date NOT NULL,
    valid_to date,
    source text NOT NULL,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT price_references_check CHECK (((valid_to IS NULL) OR (valid_to >= valid_from))),
    CONSTRAINT price_references_currency_check CHECK (((currency)::text = upper((currency)::text))),
    CONSTRAINT price_references_price_base_check CHECK ((price_base > (0)::numeric)),
    CONSTRAINT price_references_source_check CHECK ((source = ANY (ARRAY['agreed'::text, 'accepted'::text])))
);


--
-- Name: product_uoms; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.product_uoms (
    product_id uuid NOT NULL,
    uom text NOT NULL,
    factor_to_base numeric(14,6) NOT NULL,
    CONSTRAINT product_uoms_factor_to_base_check CHECK ((factor_to_base > (0)::numeric)),
    CONSTRAINT product_uoms_uom_check CHECK ((uom = upper(uom)))
);


--
-- Name: products; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.products (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    base_uom text NOT NULL,
    rise_threshold numeric(6,4),
    active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT products_base_uom_check CHECK ((base_uom = upper(base_uom))),
    CONSTRAINT products_rise_threshold_check CHECK (((rise_threshold >= (0)::numeric) AND (rise_threshold <= (1)::numeric)))
);


--
-- Name: reviewers; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.reviewers (
    user_id uuid NOT NULL,
    role text DEFAULT 'reviewer'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT reviewers_role_check CHECK ((role = ANY (ARRAY['reviewer'::text, 'admin'::text])))
);


--
-- Name: reviews; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.reviews (
    id bigint NOT NULL,
    invoice_id uuid NOT NULL,
    line_id uuid,
    reviewer uuid NOT NULL,
    action text NOT NULL,
    detail jsonb,
    at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: reviews_id_seq; Type: SEQUENCE; Schema: pw; Owner: -
--

ALTER TABLE pw.reviews ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME pw.reviews_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: settings; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.settings (
    key text NOT NULL,
    value jsonb NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: supplier_bank_accounts; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.supplier_bank_accounts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    supplier_id uuid NOT NULL,
    account_hash text NOT NULL,
    last4 text,
    first_seen_at timestamp with time zone DEFAULT now() NOT NULL,
    confirmed_by uuid,
    confirmed_at timestamp with time zone,
    CONSTRAINT supplier_bank_accounts_account_hash_check CHECK ((account_hash ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT supplier_bank_accounts_last4_check CHECK ((char_length(last4) <= 4))
);


--
-- Name: supplier_contacts; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.supplier_contacts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    supplier_id uuid NOT NULL,
    email text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT supplier_contacts_email_check CHECK ((email ~~ '%@%'::text))
);


--
-- Name: supplier_items; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.supplier_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    supplier_id uuid NOT NULL,
    supplier_code_norm text NOT NULL,
    product_id uuid NOT NULL,
    source text NOT NULL,
    confirmed_by uuid,
    confirmed_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT supplier_items_source_check CHECK ((source = ANY (ARRAY['import'::text, 'click'::text]))),
    CONSTRAINT supplier_items_supplier_code_norm_check CHECK ((supplier_code_norm = upper(regexp_replace(supplier_code_norm, '[\s-]'::text, ''::text, 'g'::text))))
);


--
-- Name: suppliers; Type: TABLE; Schema: pw; Owner: -
--

CREATE TABLE pw.suppliers (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    default_currency character(3) DEFAULT 'EUR'::bpchar NOT NULL,
    rise_threshold numeric(6,4),
    active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT suppliers_default_currency_check CHECK (((default_currency)::text = upper((default_currency)::text))),
    CONSTRAINT suppliers_rise_threshold_check CHECK (((rise_threshold >= (0)::numeric) AND (rise_threshold <= (1)::numeric)))
);


--
-- Name: documents documents_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.documents
    ADD CONSTRAINT documents_pkey PRIMARY KEY (id);


--
-- Name: documents documents_sha256_key; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.documents
    ADD CONSTRAINT documents_sha256_key UNIQUE (sha256);


--
-- Name: events events_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.events
    ADD CONSTRAINT events_pkey PRIMARY KEY (id);


--
-- Name: exports exports_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.exports
    ADD CONSTRAINT exports_pkey PRIMARY KEY (id);


--
-- Name: flags flags_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.flags
    ADD CONSTRAINT flags_pkey PRIMARY KEY (id);


--
-- Name: invoice_lines invoice_lines_invoice_id_line_no_key; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.invoice_lines
    ADD CONSTRAINT invoice_lines_invoice_id_line_no_key UNIQUE (invoice_id, line_no);


--
-- Name: invoice_lines invoice_lines_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.invoice_lines
    ADD CONSTRAINT invoice_lines_pkey PRIMARY KEY (id);


--
-- Name: invoices invoices_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.invoices
    ADD CONSTRAINT invoices_pkey PRIMARY KEY (id);


--
-- Name: messages messages_message_id_key; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.messages
    ADD CONSTRAINT messages_message_id_key UNIQUE (message_id);


--
-- Name: messages messages_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.messages
    ADD CONSTRAINT messages_pkey PRIMARY KEY (id);


--
-- Name: outbound_messages outbound_messages_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.outbound_messages
    ADD CONSTRAINT outbound_messages_pkey PRIMARY KEY (id);


--
-- Name: price_events price_events_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.price_events
    ADD CONSTRAINT price_events_pkey PRIMARY KEY (id);


--
-- Name: price_references price_references_no_overlap; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.price_references
    ADD CONSTRAINT price_references_no_overlap EXCLUDE USING gist (supplier_id WITH =, product_id WITH =, currency WITH =, daterange(valid_from, COALESCE(valid_to, 'infinity'::date), '[]'::text) WITH &&);


--
-- Name: price_references price_references_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.price_references
    ADD CONSTRAINT price_references_pkey PRIMARY KEY (id);


--
-- Name: product_uoms product_uoms_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.product_uoms
    ADD CONSTRAINT product_uoms_pkey PRIMARY KEY (product_id, uom);


--
-- Name: products products_code_key; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.products
    ADD CONSTRAINT products_code_key UNIQUE (code);


--
-- Name: products products_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.products
    ADD CONSTRAINT products_pkey PRIMARY KEY (id);


--
-- Name: reviewers reviewers_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.reviewers
    ADD CONSTRAINT reviewers_pkey PRIMARY KEY (user_id);


--
-- Name: reviews reviews_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.reviews
    ADD CONSTRAINT reviews_pkey PRIMARY KEY (id);


--
-- Name: settings settings_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.settings
    ADD CONSTRAINT settings_pkey PRIMARY KEY (key);


--
-- Name: supplier_bank_accounts supplier_bank_accounts_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.supplier_bank_accounts
    ADD CONSTRAINT supplier_bank_accounts_pkey PRIMARY KEY (id);


--
-- Name: supplier_bank_accounts supplier_bank_accounts_supplier_id_account_hash_key; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.supplier_bank_accounts
    ADD CONSTRAINT supplier_bank_accounts_supplier_id_account_hash_key UNIQUE (supplier_id, account_hash);


--
-- Name: supplier_contacts supplier_contacts_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.supplier_contacts
    ADD CONSTRAINT supplier_contacts_pkey PRIMARY KEY (id);


--
-- Name: supplier_items supplier_items_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.supplier_items
    ADD CONSTRAINT supplier_items_pkey PRIMARY KEY (id);


--
-- Name: supplier_items supplier_items_supplier_id_supplier_code_norm_key; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.supplier_items
    ADD CONSTRAINT supplier_items_supplier_id_supplier_code_norm_key UNIQUE (supplier_id, supplier_code_norm);


--
-- Name: suppliers suppliers_pkey; Type: CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.suppliers
    ADD CONSTRAINT suppliers_pkey PRIMARY KEY (id);


--
-- Name: events_invoice_idx; Type: INDEX; Schema: pw; Owner: -
--

CREATE INDEX events_invoice_idx ON pw.events USING btree (invoice_id, at);


--
-- Name: exports_csv_uq; Type: INDEX; Schema: pw; Owner: -
--

CREATE UNIQUE INDEX exports_csv_uq ON pw.exports USING btree (invoice_id) WHERE (kind = 'csv'::text);


--
-- Name: exports_report_uq; Type: INDEX; Schema: pw; Owner: -
--

CREATE UNIQUE INDEX exports_report_uq ON pw.exports USING btree (week_start) WHERE (kind = 'report'::text);


--
-- Name: flags_open_idx; Type: INDEX; Schema: pw; Owner: -
--

CREATE INDEX flags_open_idx ON pw.flags USING btree (invoice_id) WHERE (resolved_at IS NULL);


--
-- Name: invoices_status_idx; Type: INDEX; Schema: pw; Owner: -
--

CREATE INDEX invoices_status_idx ON pw.invoices USING btree (status, next_retry_at);


--
-- Name: invoices_supplier_number_uq; Type: INDEX; Schema: pw; Owner: -
--

CREATE UNIQUE INDEX invoices_supplier_number_uq ON pw.invoices USING btree (supplier_id, invoice_number) WHERE ((supplier_id IS NOT NULL) AND (invoice_number IS NOT NULL) AND (duplicate_of IS NULL));


--
-- Name: products_code_trgm; Type: INDEX; Schema: pw; Owner: -
--

CREATE INDEX products_code_trgm ON pw.products USING gin (code extensions.gin_trgm_ops);


--
-- Name: products_name_trgm; Type: INDEX; Schema: pw; Owner: -
--

CREATE INDEX products_name_trgm ON pw.products USING gin (name extensions.gin_trgm_ops);


--
-- Name: supplier_contacts_email_uq; Type: INDEX; Schema: pw; Owner: -
--

CREATE UNIQUE INDEX supplier_contacts_email_uq ON pw.supplier_contacts USING btree (lower(email));


--
-- Name: invoices invoices_touch; Type: TRIGGER; Schema: pw; Owner: -
--

CREATE TRIGGER invoices_touch BEFORE UPDATE ON pw.invoices FOR EACH ROW EXECUTE FUNCTION pw.touch_updated_at();


--
-- Name: documents documents_message_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.documents
    ADD CONSTRAINT documents_message_id_fkey FOREIGN KEY (message_id) REFERENCES pw.messages(id);


--
-- Name: events events_invoice_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.events
    ADD CONSTRAINT events_invoice_id_fkey FOREIGN KEY (invoice_id) REFERENCES pw.invoices(id);


--
-- Name: exports exports_invoice_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.exports
    ADD CONSTRAINT exports_invoice_id_fkey FOREIGN KEY (invoice_id) REFERENCES pw.invoices(id);


--
-- Name: flags flags_invoice_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.flags
    ADD CONSTRAINT flags_invoice_id_fkey FOREIGN KEY (invoice_id) REFERENCES pw.invoices(id);


--
-- Name: flags flags_line_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.flags
    ADD CONSTRAINT flags_line_id_fkey FOREIGN KEY (line_id) REFERENCES pw.invoice_lines(id);


--
-- Name: invoice_lines invoice_lines_invoice_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.invoice_lines
    ADD CONSTRAINT invoice_lines_invoice_id_fkey FOREIGN KEY (invoice_id) REFERENCES pw.invoices(id);


--
-- Name: invoice_lines invoice_lines_product_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.invoice_lines
    ADD CONSTRAINT invoice_lines_product_id_fkey FOREIGN KEY (product_id) REFERENCES pw.products(id);


--
-- Name: invoice_lines invoice_lines_suggested_product_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.invoice_lines
    ADD CONSTRAINT invoice_lines_suggested_product_id_fkey FOREIGN KEY (suggested_product_id) REFERENCES pw.products(id);


--
-- Name: invoices invoices_bank_account_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.invoices
    ADD CONSTRAINT invoices_bank_account_id_fkey FOREIGN KEY (bank_account_id) REFERENCES pw.supplier_bank_accounts(id);


--
-- Name: invoices invoices_document_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.invoices
    ADD CONSTRAINT invoices_document_id_fkey FOREIGN KEY (document_id) REFERENCES pw.documents(id);


--
-- Name: invoices invoices_duplicate_of_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.invoices
    ADD CONSTRAINT invoices_duplicate_of_fkey FOREIGN KEY (duplicate_of) REFERENCES pw.invoices(id);


--
-- Name: invoices invoices_message_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.invoices
    ADD CONSTRAINT invoices_message_id_fkey FOREIGN KEY (message_id) REFERENCES pw.messages(id);


--
-- Name: invoices invoices_supplier_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.invoices
    ADD CONSTRAINT invoices_supplier_id_fkey FOREIGN KEY (supplier_id) REFERENCES pw.suppliers(id);


--
-- Name: outbound_messages outbound_messages_invoice_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.outbound_messages
    ADD CONSTRAINT outbound_messages_invoice_id_fkey FOREIGN KEY (invoice_id) REFERENCES pw.invoices(id);


--
-- Name: price_events price_events_invoice_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.price_events
    ADD CONSTRAINT price_events_invoice_id_fkey FOREIGN KEY (invoice_id) REFERENCES pw.invoices(id);


--
-- Name: price_events price_events_line_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.price_events
    ADD CONSTRAINT price_events_line_id_fkey FOREIGN KEY (line_id) REFERENCES pw.invoice_lines(id);


--
-- Name: price_events price_events_product_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.price_events
    ADD CONSTRAINT price_events_product_id_fkey FOREIGN KEY (product_id) REFERENCES pw.products(id);


--
-- Name: price_events price_events_supplier_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.price_events
    ADD CONSTRAINT price_events_supplier_id_fkey FOREIGN KEY (supplier_id) REFERENCES pw.suppliers(id);


--
-- Name: price_references price_references_product_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.price_references
    ADD CONSTRAINT price_references_product_id_fkey FOREIGN KEY (product_id) REFERENCES pw.products(id);


--
-- Name: price_references price_references_supplier_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.price_references
    ADD CONSTRAINT price_references_supplier_id_fkey FOREIGN KEY (supplier_id) REFERENCES pw.suppliers(id);


--
-- Name: product_uoms product_uoms_product_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.product_uoms
    ADD CONSTRAINT product_uoms_product_id_fkey FOREIGN KEY (product_id) REFERENCES pw.products(id);


--
-- Name: reviews reviews_invoice_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.reviews
    ADD CONSTRAINT reviews_invoice_id_fkey FOREIGN KEY (invoice_id) REFERENCES pw.invoices(id);


--
-- Name: reviews reviews_line_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.reviews
    ADD CONSTRAINT reviews_line_id_fkey FOREIGN KEY (line_id) REFERENCES pw.invoice_lines(id);


--
-- Name: supplier_bank_accounts supplier_bank_accounts_supplier_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.supplier_bank_accounts
    ADD CONSTRAINT supplier_bank_accounts_supplier_id_fkey FOREIGN KEY (supplier_id) REFERENCES pw.suppliers(id);


--
-- Name: supplier_contacts supplier_contacts_supplier_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.supplier_contacts
    ADD CONSTRAINT supplier_contacts_supplier_id_fkey FOREIGN KEY (supplier_id) REFERENCES pw.suppliers(id);


--
-- Name: supplier_items supplier_items_product_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.supplier_items
    ADD CONSTRAINT supplier_items_product_id_fkey FOREIGN KEY (product_id) REFERENCES pw.products(id);


--
-- Name: supplier_items supplier_items_supplier_id_fkey; Type: FK CONSTRAINT; Schema: pw; Owner: -
--

ALTER TABLE ONLY pw.supplier_items
    ADD CONSTRAINT supplier_items_supplier_id_fkey FOREIGN KEY (supplier_id) REFERENCES pw.suppliers(id);


--
-- Name: documents; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.documents ENABLE ROW LEVEL SECURITY;

--
-- Name: events; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.events ENABLE ROW LEVEL SECURITY;

--
-- Name: exports; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.exports ENABLE ROW LEVEL SECURITY;

--
-- Name: flags; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.flags ENABLE ROW LEVEL SECURITY;

--
-- Name: invoice_lines; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.invoice_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: invoices; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.invoices ENABLE ROW LEVEL SECURITY;

--
-- Name: messages; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.messages ENABLE ROW LEVEL SECURITY;

--
-- Name: outbound_messages; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.outbound_messages ENABLE ROW LEVEL SECURITY;

--
-- Name: price_events; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.price_events ENABLE ROW LEVEL SECURITY;

--
-- Name: price_references; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.price_references ENABLE ROW LEVEL SECURITY;

--
-- Name: product_uoms; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.product_uoms ENABLE ROW LEVEL SECURITY;

--
-- Name: products; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.products ENABLE ROW LEVEL SECURITY;

--
-- Name: documents pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.documents TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: events pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.events TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: exports pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.exports TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: flags pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.flags TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: invoice_lines pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.invoice_lines TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: invoices pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.invoices TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: messages pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.messages TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: outbound_messages pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.outbound_messages TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: price_events pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.price_events TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: price_references pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.price_references TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: product_uoms pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.product_uoms TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: products pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.products TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: reviewers pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.reviewers TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: reviews pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.reviews TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: settings pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.settings TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: supplier_bank_accounts pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.supplier_bank_accounts TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: supplier_contacts pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.supplier_contacts TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: supplier_items pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.supplier_items TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: suppliers pw_n8n_rw; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY pw_n8n_rw ON pw.suppliers TO pw_n8n USING (true) WITH CHECK (true);


--
-- Name: documents reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.documents FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: events reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.events FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: exports reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.exports FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: flags reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.flags FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: invoice_lines reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.invoice_lines FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: invoices reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.invoices FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: messages reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.messages FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: outbound_messages reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.outbound_messages FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: price_events reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.price_events FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: price_references reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.price_references FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: product_uoms reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.product_uoms FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: products reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.products FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: reviewers reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.reviewers FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: reviews reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.reviews FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: settings reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.settings FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: supplier_bank_accounts reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.supplier_bank_accounts FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: supplier_contacts reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.supplier_contacts FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: supplier_items reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.supplier_items FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: suppliers reviewer_read; Type: POLICY; Schema: pw; Owner: -
--

CREATE POLICY reviewer_read ON pw.suppliers FOR SELECT TO authenticated USING (pw.is_reviewer());


--
-- Name: reviewers; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.reviewers ENABLE ROW LEVEL SECURITY;

--
-- Name: reviews; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.reviews ENABLE ROW LEVEL SECURITY;

--
-- Name: settings; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.settings ENABLE ROW LEVEL SECURITY;

--
-- Name: supplier_bank_accounts; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.supplier_bank_accounts ENABLE ROW LEVEL SECURITY;

--
-- Name: supplier_contacts; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.supplier_contacts ENABLE ROW LEVEL SECURITY;

--
-- Name: supplier_items; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.supplier_items ENABLE ROW LEVEL SECURITY;

--
-- Name: suppliers; Type: ROW SECURITY; Schema: pw; Owner: -
--

ALTER TABLE pw.suppliers ENABLE ROW LEVEL SECURITY;

--
-- PostgreSQL database dump complete
--

\unrestrict sNOSjTWBVUU2mhVl4pH2COlMsj96U4ioAZwNrcuJhbKhh09sXv1DviXjVmvg8Zg

