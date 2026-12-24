# frozen_string_literal: true

require "date"
require "fileutils"
require "time"

module CoopStore
  DB_NAME = :coop
  DB_PATH = File.expand_path("../database/coop.sqlite", __dir__)
  MIN_CBU_RETENTION = 1000.0
  DIVIDEND_RATE = 0.085 # 8.5% annual share capital dividend estimate
  PATRONAGE_RATE = 0.02 # 2.0% patronage bonus on savings/loans

  LOAN_PRODUCTS = [
    {
      "code" => "MPL",
      "name" => "Multi-Purpose Loan",
      "annual_rate" => 12.0,
      "fee_pct" => 2.0,
      "min_amount" => 5000.0,
      "max_amount" => 150000.0,
      "min_term" => 3,
      "max_term" => 36,
      "required_comakers" => 1
    },
    {
      "code" => "EMR",
      "name" => "Emergency Medical Loan",
      "annual_rate" => 8.0,
      "fee_pct" => 1.0,
      "min_amount" => 3000.0,
      "max_amount" => 50000.0,
      "min_term" => 3,
      "max_term" => 18,
      "required_comakers" => 1
    },
    {
      "code" => "EDU",
      "name" => "Education & Livelihood Loan",
      "annual_rate" => 10.0,
      "fee_pct" => 1.5,
      "min_amount" => 5000.0,
      "max_amount" => 100000.0,
      "min_term" => 6,
      "max_term" => 24,
      "required_comakers" => 1
    }
  ].freeze

  @mutex = Mutex.new
  @booted = false

  class << self
    def setup!
      @mutex.synchronize do
        return if @booted
        FileUtils.mkdir_p(File.dirname(DB_PATH))
        Lyn::Db.register(DB_NAME) do
          Lyn::Db.connect(DB_PATH, name: DB_NAME, wal: true)
        end
        Lyn::Live.channel("coop") { |_user| true }
        migrate_and_seed_unlocked!
        @booted = true
      end
    end

    def conn
      setup! unless @booted
      Lyn::Db.connection(DB_NAME)
    end

    def table(name)
      setup! unless @booted
      Lyn::Db.table(name, connection: DB_NAME)
    end

    def products
      LOAN_PRODUCTS.map(&:dup)
    end

    def theme
      row = table("coop_state").where("key", "theme").first
      row && row["value"] == "dark" ? "dark" : "light"
    end

    def set_theme(next_theme)
      clean = next_theme.to_s == "dark" ? "dark" : "light"
      conn.execute(
        "INSERT INTO coop_state (key, value) VALUES ('theme', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
        [clean]
      )
      clean
    end

    def all_personas
      table("members").where("active", 1).order_by("id", :asc).get.map { |m| enrich_member(m) }
    end

    def active_member
      row = table("coop_state").where("key", "active_member_id").first
      mid = row ? row["value"].to_i : 1
      m = table("members").where("id", mid).first || table("members").order_by("id", :asc).first
      enrich_member(m)
    end

    def switch_persona(member_id)
      m = table("members").where("id", member_id.to_i).first
      raise Lyn::RpcError.new("Member persona not found", 404) unless m
      conn.execute(
        "INSERT INTO coop_state (key, value) VALUES ('active_member_id', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
        [m["id"].to_s]
      )
      enrich_member(m)
    end

    def pending_approvals_count
      table("loans").where("status", "pending").count
    end

    def dashboard_payload
      member = active_member
      mid = member["id"]
      my_loans = table("loans").where("member_id", mid).order_by("id", :desc).get
      active_loans = my_loans.select { |l| l["status"] == "active" }
      active_loan_balance = active_loans.sum { |l| l["remaining_balance"].to_f }.round(2)

      ledger = table("ledger_entries").where("member_id", mid).order_by("id", :desc).limit(10).get
      incoming_comakers = table("co_maker_requests")
        .where("co_maker_id", mid)
        .where("status", "pending")
        .order_by("id", :desc)
        .get

      total_savings = (member["regular_savings"].to_f + member["time_deposit"].to_f).round(2)
      est_dividend = ((member["share_capital"].to_f * DIVIDEND_RATE) + (total_savings * PATRONAGE_RATE)).round(2)

      {
        "member" => member,
        "personas" => all_personas,
        "kpis" => {
          "share_capital" => member["share_capital"].to_f.round(2),
          "savings_balance" => total_savings,
          "regular_savings" => member["regular_savings"].to_f.round(2),
          "time_deposit" => member["time_deposit"].to_f.round(2),
          "active_loan_balance" => active_loan_balance,
          "active_loan_count" => active_loans.length,
          "pending_loan_count" => my_loans.count { |l| l["status"] == "pending" },
          "estimated_dividend" => est_dividend
        },
        "ledger" => ledger,
        "co_maker_alerts" => incoming_comakers,
        "pending_approvals" => pending_approvals_count
      }
    end

    def savings_payload
      member = active_member
      ledger = table("ledger_entries").where("member_id", member["id"]).order_by("id", :desc).limit(20).get
      {
        "member" => member,
        "ledger" => ledger
      }
    end

    def deposit(account_type:, amount:, note:)
      member = active_member
      amt = amount.to_f.round(2)
      raise Lyn::RpcError.new("Deposit amount must be at least ₱100.00", 422) if amt < 100.0
      raise Lyn::RpcError.new("Deposit amount cannot exceed ₱500,000.00 per entry", 422) if amt > 500_000.0

      col = valid_account_column(account_type)
      new_bal = (member[col].to_f + amt).round(2)
      table("members").where("id", member["id"]).update(col => new_bal)

      ref = next_ref("DEP")
      clean_note = note.to_s.strip
      clean_note = "Cash / payroll deposit" if clean_note.empty?
      table("ledger_entries").insert(
        member_id: member["id"],
        reference: ref,
        account_type: account_label(col),
        txn_type: "Deposit",
        amount: amt,
        balance_after: new_bal,
        note: clean_note,
        created_at: Date.today.iso8601
      )
      Lyn::Live.notify("coop", { "action" => "deposit", "ref" => ref })
      savings_payload
    end

    def withdraw(account_type:, amount:, note:)
      member = active_member
      amt = amount.to_f.round(2)
      raise Lyn::RpcError.new("Withdrawal amount must be at least ₱100.00", 422) if amt < 100.0

      col = valid_account_column(account_type)
      cur_bal = member[col].to_f
      if col == "share_capital" && (cur_bal - amt) < MIN_CBU_RETENTION
        raise Lyn::RpcError.new("Share Capital (CBU) must retain a minimum balance of ₱1,000.00", 422)
      end
      raise Lyn::RpcError.new("Insufficient balance in #{account_label(col)}", 422) if amt > cur_bal

      new_bal = (cur_bal - amt).round(2)
      table("members").where("id", member["id"]).update(col => new_bal)

      ref = next_ref("WDR")
      clean_note = note.to_s.strip
      clean_note = "Member counter withdrawal" if clean_note.empty?
      table("ledger_entries").insert(
        member_id: member["id"],
        reference: ref,
        account_type: account_label(col),
        txn_type: "Withdrawal",
        amount: -amt,
        balance_after: new_bal,
        note: clean_note,
        created_at: Date.today.iso8601
      )
      Lyn::Live.notify("coop", { "action" => "withdraw", "ref" => ref })
      savings_payload
    end

    def loans_payload
      member = active_member
      mid = member["id"]
      my_loans = table("loans").where("member_id", mid).order_by("id", :desc).get.map { |l| enrich_loan(l) }
      peers = table("members").where("active", 1).order_by("name", :asc).get
        .reject { |m| m["id"].to_i == mid }
        .map { |m| { "id" => m["id"].to_i, "name" => m["name"], "member_code" => m["member_code"], "role_title" => m["role_title"] } }
      incoming_comakers = table("co_maker_requests").where("co_maker_id", mid).order_by("id", :desc).get

      {
        "member" => member,
        "products" => products,
        "my_loans" => my_loans,
        "peers" => peers,
        "incoming_comakers" => incoming_comakers,
        "pending_approvals" => pending_approvals_count
      }
    end

    def apply_loan(product_code:, principal:, term_months:, purpose:, co_maker_ids:)
      member = active_member
      prod = LOAN_PRODUCTS.find { |p| p["code"] == product_code.to_s } || LOAN_PRODUCTS.first
      amt = principal.to_f.round(2)
      term = term_months.to_i
      clean_purpose = purpose.to_s.strip

      if amt < prod["min_amount"] || amt > prod["max_amount"]
        raise Lyn::RpcError.new("Amount must be between ₱#{prod['min_amount'].to_i} and ₱#{prod['max_amount'].to_i}", 422)
      end
      if term < prod["min_term"] || term > prod["max_term"]
        raise Lyn::RpcError.new("Term must be between #{prod['min_term']} and #{prod['max_term']} months", 422)
      end
      raise Lyn::RpcError.new("Please describe the loan purpose", 422) if clean_purpose.length < 4

      cm_ids = Array(co_maker_ids).map(&:to_i).uniq.reject { |id| id <= 0 || id == member["id"] }
      if cm_ids.length < prod["required_comakers"]
        raise Lyn::RpcError.new("Please select at least #{prod['required_comakers']} co-maker(s)", 422)
      end

      peers = table("members").where("id", "IN", cm_ids).get
      cm_names = peers.map { |p| p["name"] }

      quote = compute_loan_quote(amt, prod["annual_rate"], term, prod["fee_pct"])
      loan_no = next_ref("LN")
      now = Date.today.iso8601

      loan_id = table("loans").insert(
        loan_number: loan_no,
        member_id: member["id"],
        product_code: prod["code"],
        product_name: prod["name"],
        principal: amt,
        annual_rate: prod["annual_rate"],
        term_months: term,
        processing_fee: quote["processing_fee"],
        monthly_payment: quote["monthly_payment"],
        total_payable: quote["total_payable"],
        remaining_balance: quote["total_payable"],
        paid_installments: 0,
        purpose: clean_purpose,
        co_maker_ids: cm_ids.join(","),
        co_maker_names: cm_names.join(", "),
        status: "pending",
        reviewer_name: nil,
        reviewer_note: nil,
        created_at: now
      )

      share = (amt / [peers.length, 1].max).round(2)
      peers.each do |peer|
        table("co_maker_requests").insert(
          loan_id: loan_id,
          loan_number: loan_no,
          borrower_id: member["id"],
          borrower_name: member["name"],
          co_maker_id: peer["id"].to_i,
          co_maker_name: peer["name"],
          guaranteed_amount: share,
          status: "pending",
          note: "",
          created_at: now
        )
      end

      Lyn::Live.notify("coop", { "action" => "apply_loan", "loan_number" => loan_no })
      loans_payload.merge("created_loan_number" => loan_no)
    end

    def repay_installment(loan_id)
      member = active_member
      loan = table("loans").where("id", loan_id.to_i).first
      raise Lyn::RpcError.new("Loan not found", 404) unless loan
      raise Lyn::RpcError.new("Only active loans can accept installment payments", 422) unless loan["status"] == "active"

      rem = loan["remaining_balance"].to_f
      pay_amt = [loan["monthly_payment"].to_f, rem].min.round(2)
      sav = member["regular_savings"].to_f
      raise Lyn::RpcError.new("Insufficient Regular Savings to pay installment", 422) if pay_amt > sav

      new_sav = (sav - pay_amt).round(2)
      new_rem = [0.0, (rem - pay_amt)].max.round(2)
      new_paid = loan["paid_installments"].to_i + 1
      new_status = new_rem <= 0.01 ? "paid" : "active"

      table("members").where("id", member["id"]).update(regular_savings: new_sav)
      table("loans").where("id", loan["id"].to_i).update(
        remaining_balance: new_rem,
        paid_installments: new_paid,
        status: new_status
      )
      table("ledger_entries").insert(
        member_id: member["id"],
        reference: next_ref("PAY"),
        account_type: "Regular Savings",
        txn_type: "Loan Repayment",
        amount: -pay_amt,
        balance_after: new_sav,
        note: "Installment ##{new_paid} for #{loan['loan_number']}",
        created_at: Date.today.iso8601
      )
      Lyn::Live.notify("coop", { "action" => "repay_loan", "loan_id" => loan["id"].to_i })
      loans_payload
    end

    def respond_comaker(req_id, decision)
      member = active_member
      rec = table("co_maker_requests").where("id", req_id.to_i).first
      raise Lyn::RpcError.new("Co-maker request not found", 404) unless rec
      clean = %w[accepted declined].include?(decision.to_s) ? decision.to_s : nil
      raise Lyn::RpcError.new("Invalid co-maker response", 422) unless clean

      table("co_maker_requests").where("id", req_id.to_i).update(
        status: clean,
        note: "Responded by #{member['name']}"
      )
      Lyn::Live.notify("coop", { "action" => "comaker_response", "id" => req_id.to_i })
      dashboard_payload
    end

    def approvals_payload
      member = active_member
      rows = conn.query(
        "SELECT l.*, m.name AS borrower_name, m.member_code AS borrower_code, m.share_capital AS borrower_cbu " \
        "FROM loans l JOIN members m ON m.id = l.member_id " \
        "ORDER BY CASE l.status WHEN 'pending' THEN 0 ELSE 1 END, l.id DESC;"
      )
      pending = rows.select { |l| l["status"] == "pending" }
      history = rows.reject { |l| l["status"] == "pending" }
      {
        "member" => member,
        "pending_loans" => pending,
        "history_loans" => history,
        "pending_approvals" => pending.length
      }
    end

    def review_loan(loan_id:, decision:, note:)
      actor = active_member
      unless actor["is_officer"]
        raise Lyn::RpcError.new("Officer privileges required to approve or decline loans", 403)
      end

      loan = table("loans").where("id", loan_id.to_i).first
      raise Lyn::RpcError.new("Loan application not found", 404) unless loan
      raise Lyn::RpcError.new("Loan has already been reviewed", 422) unless loan["status"] == "pending"

      clean = decision.to_s == "approve" ? "approve" : (decision.to_s == "decline" ? "decline" : nil)
      raise Lyn::RpcError.new("Invalid review action", 422) unless clean

      remarks = note.to_s.strip
      if clean == "approve"
        borrower = table("members").where("id", loan["member_id"].to_i).first
        net_proceeds = (loan["principal"].to_f - loan["processing_fee"].to_f).round(2)
        new_sav = (borrower["regular_savings"].to_f + net_proceeds).round(2)

        table("loans").where("id", loan["id"].to_i).update(
          status: "active",
          reviewer_name: actor["name"],
          reviewer_note: remarks.empty? ? "Approved & disbursed by #{actor['role_title']}" : remarks
        )
        table("members").where("id", borrower["id"].to_i).update(regular_savings: new_sav)
        table("ledger_entries").insert(
          member_id: borrower["id"].to_i,
          reference: next_ref("DIS"),
          account_type: "Regular Savings",
          txn_type: "Loan Proceeds",
          amount: net_proceeds,
          balance_after: new_sav,
          note: "Disbursement for #{loan['loan_number']} (net of fee)",
          created_at: Date.today.iso8601
        )
      else
        table("loans").where("id", loan["id"].to_i).update(
          status: "declined",
          reviewer_name: actor["name"],
          reviewer_note: remarks.empty? ? "Declined during credit review" : remarks
        )
      end

      Lyn::Live.notify("coop", { "action" => "review_loan", "loan_id" => loan["id"].to_i })
      approvals_payload
    end

    def compute_loan_quote(principal, annual_rate, term_months, fee_pct)
      p_amt = principal.to_f
      months = [term_months.to_i, 1].max
      total_interest = (p_amt * (annual_rate.to_f / 100.0) * (months / 12.0)).round(2)
      total_payable = (p_amt + total_interest).round(2)
      monthly = (total_payable / months).round(2)
      fee = (p_amt * (fee_pct.to_f / 100.0)).round(2)
      net = (p_amt - fee).round(2)
      {
        "monthly_payment" => monthly,
        "processing_fee" => fee,
        "net_proceeds" => net,
        "total_interest" => total_interest,
        "total_payable" => total_payable
      }
    end

    private

    def valid_account_column(acct)
      case acct.to_s
      when "share_capital" then "share_capital"
      when "time_deposit" then "time_deposit"
      else "regular_savings"
      end
    end

    def account_label(col)
      case col
      when "share_capital" then "Share Capital (CBU)"
      when "time_deposit" then "Time Deposit"
      else "Regular Savings"
      end
    end

    def next_ref(prefix)
      "#{prefix}-#{Date.today.strftime('%y%m')}-#{rand(1000..9999)}"
    end

    def initials_for(name)
      parts = name.to_s.split(/\s+/).reject(&:empty?)
      return "BC" if parts.empty?
      return parts[0][0, 2].upcase if parts.length == 1
      "#{parts[0][0]}#{parts[-1][0]}".upcase
    end

    def enrich_member(m)
      return nil unless m
      {
        "id" => m["id"].to_i,
        "member_code" => m["member_code"].to_s,
        "name" => m["name"].to_s,
        "initials" => initials_for(m["name"].to_s),
        "email" => m["email"].to_s,
        "role" => m["role"].to_s,
        "role_title" => m["role_title"].to_s,
        "department" => m["department"].to_s,
        "share_capital" => m["share_capital"].to_f.round(2),
        "regular_savings" => m["regular_savings"].to_f.round(2),
        "time_deposit" => m["time_deposit"].to_f.round(2),
        "is_officer" => m["is_officer"].to_i == 1
      }
    end

    def enrich_loan(l)
      term = [l["term_months"].to_i, 1].max
      paid = l["paid_installments"].to_i
      monthly = l["monthly_payment"].to_f
      base_date = begin
                    Date.parse(l["created_at"].to_s)
                  rescue ArgumentError
                    Date.today
                  end
      schedule = (1..[term, 12].min).map do |inst|
        {
          "installment" => inst,
          "due_date" => (base_date >> inst).iso8601,
          "amount" => monthly,
          "paid" => inst <= paid
        }
      end
      l.merge(
        "id" => l["id"].to_i,
        "term_months" => term,
        "paid_installments" => paid,
        "principal" => l["principal"].to_f.round(2),
        "monthly_payment" => monthly.round(2),
        "remaining_balance" => l["remaining_balance"].to_f.round(2),
        "schedule" => schedule
      )
    end

    def migrate_and_seed_unlocked!
      c = Lyn::Db.connection(DB_NAME)
      c.execute(<<~SQL)
        CREATE TABLE IF NOT EXISTS coop_state (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS members (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          member_code TEXT NOT NULL UNIQUE,
          name TEXT NOT NULL,
          email TEXT NOT NULL UNIQUE,
          role TEXT NOT NULL,
          role_title TEXT NOT NULL,
          department TEXT NOT NULL,
          share_capital REAL NOT NULL DEFAULT 0,
          regular_savings REAL NOT NULL DEFAULT 0,
          time_deposit REAL NOT NULL DEFAULT 0,
          is_officer INTEGER NOT NULL DEFAULT 0,
          active INTEGER NOT NULL DEFAULT 1
        );
        CREATE TABLE IF NOT EXISTS ledger_entries (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          member_id INTEGER NOT NULL,
          reference TEXT NOT NULL,
          account_type TEXT NOT NULL,
          txn_type TEXT NOT NULL,
          amount REAL NOT NULL,
          balance_after REAL NOT NULL,
          note TEXT NOT NULL,
          created_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS loans (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          loan_number TEXT NOT NULL UNIQUE,
          member_id INTEGER NOT NULL,
          product_code TEXT NOT NULL,
          product_name TEXT NOT NULL,
          principal REAL NOT NULL,
          annual_rate REAL NOT NULL,
          term_months INTEGER NOT NULL,
          processing_fee REAL NOT NULL,
          monthly_payment REAL NOT NULL,
          total_payable REAL NOT NULL,
          remaining_balance REAL NOT NULL,
          paid_installments INTEGER NOT NULL DEFAULT 0,
          purpose TEXT NOT NULL,
          co_maker_ids TEXT NOT NULL DEFAULT '',
          co_maker_names TEXT NOT NULL DEFAULT '',
          status TEXT NOT NULL DEFAULT 'pending',
          reviewer_name TEXT,
          reviewer_note TEXT,
          created_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS co_maker_requests (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          loan_id INTEGER NOT NULL,
          loan_number TEXT NOT NULL,
          borrower_id INTEGER NOT NULL,
          borrower_name TEXT NOT NULL,
          co_maker_id INTEGER NOT NULL,
          co_maker_name TEXT NOT NULL,
          guaranteed_amount REAL NOT NULL,
          status TEXT NOT NULL DEFAULT 'pending',
          note TEXT NOT NULL DEFAULT '',
          created_at TEXT NOT NULL
        );
      SQL

      existing = c.query_one("SELECT COUNT(*) AS cnt FROM members;")
      return if existing && existing["cnt"].to_i > 0

      today = Date.today
      d0 = today.iso8601
      d1 = (today - 4).iso8601
      d2 = (today - 12).iso8601
      d3 = (today - 26).iso8601
      d4 = (today - 40).iso8601

      c.execute(<<~SQL)
        INSERT INTO members (id, member_code, name, email, role, role_title, department, share_capital, regular_savings, time_deposit, is_officer, active) VALUES
          (1, 'BC-0001', 'Elena Santos',     'elena@bayanicoop.ph', 'board_chair',  'Board Chair',  'Executive Board',  85000.0, 62400.0, 45000.0, 1, 1),
          (2, 'BC-0002', 'Marco Villanueva', 'marco@bayanicoop.ph', 'loan_officer', 'Loan Officer', 'Credit Committee', 48000.0, 34500.0, 20000.0, 1, 1),
          (3, 'BC-0003', 'Carla Mendoza',    'carla@bayanicoop.ph', 'member',       'Member',       'Operations',       24000.0, 18750.0, 10000.0, 0, 1),
          (4, 'BC-0004', 'David Cruz',       'david@bayanicoop.ph', 'treasurer',    'Treasurer',    'Treasury & Audit', 64000.0, 51200.0, 35000.0, 1, 1);

        INSERT INTO coop_state (key, value) VALUES
          ('active_member_id', '1'),
          ('theme', 'light');

        INSERT INTO ledger_entries (member_id, reference, account_type, txn_type, amount, balance_after, note, created_at) VALUES
          (1, 'CBU-2601-1011', 'Share Capital (CBU)', 'Deposit',         10000.0, 85000.0, 'Quarterly share capital build-up', '#{d3}'),
          (1, 'SAV-2601-1024', 'Regular Savings',     'Deposit',          8500.0, 66133.33, 'Payroll savings allocation',      '#{d2}'),
          (1, 'PAY-2601-1088', 'Regular Savings',     'Loan Repayment',  -3733.33, 62400.0, 'Installment #2 for LN-2601-4012', '#{d1}'),
          (1, 'TD-2601-1099',  'Time Deposit',        'Deposit',         15000.0, 45000.0, '12-month cooperative time deposit','#{d0}'),

          (2, 'CBU-2601-2001', 'Share Capital (CBU)', 'Deposit',          6000.0, 48000.0, 'Monthly CBU contribution',        '#{d2}'),
          (2, 'SAV-2601-2019', 'Regular Savings',     'Deposit',          5500.0, 34500.0, 'Payroll credit',                  '#{d1}'),

          (3, 'CBU-2601-3004', 'Share Capital (CBU)', 'Deposit',          3000.0, 24000.0, 'Monthly CBU pledge',              '#{d2}'),
          (3, 'SAV-2601-3018', 'Regular Savings',     'Deposit',          4250.0, 18750.0, 'Bi-weekly savings deposit',       '#{d1}'),

          (4, 'CBU-2601-4002', 'Share Capital (CBU)', 'Deposit',          8000.0, 64000.0, 'Treasury CBU build-up',           '#{d2}'),
          (4, 'SAV-2601-4015', 'Regular Savings',     'Deposit',          9200.0, 51200.0, 'Savings transfer',                '#{d1}');

        INSERT INTO loans (id, loan_number, member_id, product_code, product_name, principal, annual_rate, term_months, processing_fee, monthly_payment, total_payable, remaining_balance, paid_installments, purpose, co_maker_ids, co_maker_names, status, reviewer_name, reviewer_note, created_at) VALUES
          (1, 'LN-2601-4012', 1, 'MPL', 'Multi-Purpose Loan',          40000.0, 12.0, 12, 800.0, 3733.33, 44800.0, 37333.34, 2, 'Home solar backup installation',      '4',   'David Cruz',                 'active',  'Marco Villanueva', 'CBU coverage verified', '#{d4}'),
          (2, 'LN-2602-4058', 3, 'EDU', 'Education & Livelihood Loan', 25000.0, 10.0, 12, 375.0, 2291.67, 27500.0, 27500.0,  0, 'University tuition & books',          '1,2', 'Elena Santos, Marco Villanueva', 'pending', NULL,               NULL,                    '#{d1}'),
          (3, 'LN-2602-4064', 2, 'EMR', 'Emergency Medical Loan',      18000.0,  8.0,  6, 180.0, 3120.0,  18720.0, 18720.0,  0, 'Outpatient family medical expenses',  '4',   'David Cruz',                 'pending', NULL,               NULL,                    '#{d0}'),
          (4, 'LN-2601-3990', 3, 'EMR', 'Emergency Medical Loan',      12000.0,  8.0,  6, 120.0, 2080.0,  12480.0,  8320.0,  2, 'Clinic procedure bridge',             '2',   'Marco Villanueva',           'active',  'Elena Santos',     'Approved via credit desk', '#{d3}');

        INSERT INTO co_maker_requests (loan_id, loan_number, borrower_id, borrower_name, co_maker_id, co_maker_name, guaranteed_amount, status, note, created_at) VALUES
          (2, 'LN-2602-4058', 3, 'Carla Mendoza',    1, 'Elena Santos',     12500.0, 'pending',  '', '#{d1}'),
          (2, 'LN-2602-4058', 3, 'Carla Mendoza',    2, 'Marco Villanueva', 12500.0, 'accepted', 'Confirmed payroll standing', '#{d1}'),
          (3, 'LN-2602-4064', 2, 'Marco Villanueva', 4, 'David Cruz',       18000.0, 'pending',  '', '#{d0}');
      SQL
    end
  end
end

CoopStore.setup!
