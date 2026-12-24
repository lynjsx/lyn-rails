# frozen_string_literal: true

require "date"
require "fileutils"
require "time"

module RosterStore
  DB_NAME = :roster
  DB_PATH = File.expand_path("../database/roster.sqlite", __dir__)
  OVERTIME_THRESHOLD = 40.0
  OVERTIME_MULTIPLIER = 1.5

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
        Lyn::Live.channel("roster") { |_user| true }
        Lyn::Live.channel("roster_requests") { |_user| true }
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

    def monday_of(ref = Date.today)
      d = ref.is_a?(Date) ? ref : Date.parse(ref.to_s)
      d - ((d.cwday - 1) % 7)
    rescue ArgumentError
      Date.today - ((Date.today.cwday - 1) % 7)
    end

    def week_days
      mon = monday_of
      today_iso = Date.today.iso8601
      (0..6).map do |i|
        d = mon + i
        iso = d.iso8601
        {
          "index" => i,
          "date" => iso,
          "dow" => d.strftime("%a"),
          "day_num" => d.day.to_s,
          "month" => d.strftime("%b"),
          "label" => d.strftime("%a, %b %-d"),
          "is_weekend" => d.saturday? || d.sunday?,
          "is_today" => iso == today_iso
        }
      end
    end

    def week_label
      mon = monday_of
      sun = mon + 6
      if mon.month == sun.month
        "#{mon.strftime('%b %-d')} – #{sun.strftime('%-d, %Y')}"
      else
        "#{mon.strftime('%b %-d')} – #{sun.strftime('%b %-d, %Y')}"
      end
    end

    def paid_hours(start_time, end_time, break_mins = 30)
      s = time_to_mins(start_time)
      e = time_to_mins(end_time)
      e += 1440 if e <= s
      worked = [0, (e - s) - [0, break_mins.to_i].max].max
      (worked / 60.0).round(1)
    end

    def theme
      row = table("app_state").where("key", "theme").first
      row && row["value"] == "dark" ? "dark" : "light"
    end

    def set_theme(next_theme)
      clean = next_theme.to_s == "dark" ? "dark" : "light"
      conn.execute(
        "INSERT INTO app_state (key, value) VALUES ('theme', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
        [clean]
      )
      clean
    end

    def demo_personas
      rows = conn.query(
        "SELECT e.id, e.name, e.email, e.role, e.title, d.code AS dept_code, d.color AS dept_color " \
        "FROM employees e JOIN departments d ON d.id = e.department_id " \
        "WHERE e.email IN ('elena@shiftgrid.med', 'marcus@shiftgrid.med', 'priya@shiftgrid.med') " \
        "ORDER BY CASE e.role WHEN 'manager' THEN 1 WHEN 'lead' THEN 2 ELSE 3 END;"
      )
      rows.map { |r| format_persona(r) }
    end

    def active_user
      row = table("app_state").where("key", "active_employee_id").first
      emp_id = row ? row["value"].to_i : 0
      emp = nil
      if emp_id > 0
        emp = conn.query_one(
          "SELECT e.id, e.name, e.email, e.role, e.title, d.code AS dept_code, d.color AS dept_color " \
          "FROM employees e JOIN departments d ON d.id = e.department_id WHERE e.id = ?;",
          [emp_id]
        )
      end
      emp ||= demo_personas.first
      format_persona(emp)
    end

    def switch_user(emp_id)
      emp = conn.query_one(
        "SELECT e.id, e.name, e.email, e.role, e.title, d.code AS dept_code, d.color AS dept_color " \
        "FROM employees e JOIN departments d ON d.id = e.department_id WHERE e.id = ?;",
        [emp_id.to_i]
      )
      raise Lyn::RpcError.new("Employee not found", 404) unless emp
      conn.execute(
        "INSERT INTO app_state (key, value) VALUES ('active_employee_id', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
        [emp["id"].to_s]
      )
      format_persona(emp)
    end

    def pending_count
      swaps = table("swap_requests").where("status", "pending").count
      offs = table("time_off").where("status", "pending").count
      swaps + offs
    end

    def week_roster_payload
      days = week_days
      depts = table("departments").order_by("id", :asc).get
      dept_by_id = depts.each_with_object({}) { |d, h| h[d["id"].to_i] = d }

      employees = table("employees").where("active", 1).order_by("department_id", :asc).order_by("id", :asc).get
      shifts = table("shifts").order_by("day_index", :asc).order_by("start_time", :asc).get
      approved_off = table("time_off").where("status", "approved").get

      emp_hours = Hash.new(0.0)
      emp_shifts_by_day = Hash.new { |h, k| h[k] = Hash.new { |hh, kk| hh[kk] = [] } }
      open_by_day = Hash.new { |h, k| h[k] = [] }

      assigned_count = 0
      published_count = 0
      draft_count = 0
      open_count = 0
      total_hours = 0.0
      daily_assigned = Hash.new(0)
      daily_open = Hash.new(0)

      shifts.each do |sh|
        dept = dept_by_id[sh["department_id"].to_i] || depts.first
        hrs = paid_hours(sh["start_time"], sh["end_time"], sh["break_mins"])
        day_idx = sh["day_index"].to_i
        enriched = {
          "id" => sh["id"].to_i,
          "employee_id" => sh["employee_id"] ? sh["employee_id"].to_i : 0,
          "department_id" => sh["department_id"].to_i,
          "dept_code" => dept["code"],
          "dept_name" => dept["name"],
          "dept_color" => dept["color"],
          "day_index" => day_idx,
          "work_date" => sh["work_date"].to_s,
          "start_time" => sh["start_time"].to_s,
          "end_time" => sh["end_time"].to_s,
          "break_mins" => sh["break_mins"].to_i,
          "hours" => hrs,
          "shift_type" => sh["shift_type"].to_s,
          "status" => sh["status"].to_s,
          "notes" => sh["notes"].to_s
        }

        if sh["employee_id"].nil? || sh["employee_id"].to_i == 0
          open_count += 1
          daily_open[day_idx] += 1
          open_by_day[day_idx.to_s] << enriched
        else
          eid = sh["employee_id"].to_i
          assigned_count += 1
          published_count += 1 if sh["status"] == "published"
          draft_count += 1 if sh["status"] == "draft"
          total_hours += hrs
          emp_hours[eid] = (emp_hours[eid] + hrs).round(1)
          daily_assigned[day_idx] += 1
          emp_shifts_by_day[eid][day_idx.to_s] << enriched
        end
      end

      off_by_emp_date = Hash.new { |h, k| h[k] = {} }
      approved_off.each do |o|
        eid = o["employee_id"].to_i
        days.each do |day|
          if day["date"] >= o["start_date"].to_s && day["date"] <= o["end_date"].to_s
            off_by_emp_date[eid][day["index"].to_s] = o["leave_type"].to_s.upcase
          end
        end
      end

      total_overtime = 0.0
      total_cost = 0.0
      overtime_staff_count = 0

      emp_rows = employees.map do |emp|
        eid = emp["id"].to_i
        dept = dept_by_id[emp["department_id"].to_i] || depts.first
        hrs = emp_hours[eid].round(1)
        cap = emp["max_hours_week"].to_i
        ot_over_40 = [0.0, (hrs - OVERTIME_THRESHOLD)].max.round(1)
        overtime_staff_count += 1 if ot_over_40 > 0
        total_overtime = (total_overtime + ot_over_40).round(1)

        reg_hrs = [hrs, OVERTIME_THRESHOLD].min
        rate = emp["hourly_rate"].to_f
        cost = (reg_hrs * rate) + (ot_over_40 * rate * OVERTIME_MULTIPLIER)
        total_cost += cost
        util_pct = cap > 0 ? ((hrs / cap.to_f) * 100.0).round : 0

        {
          "id" => eid,
          "department_id" => emp["department_id"].to_i,
          "dept_code" => dept["code"],
          "dept_name" => dept["name"],
          "dept_color" => dept["color"],
          "name" => emp["name"].to_s,
          "initials" => initials_for(emp["name"].to_s),
          "email" => emp["email"].to_s,
          "role" => emp["role"].to_s,
          "title" => emp["title"].to_s,
          "hourly_rate" => rate,
          "max_hours_week" => cap,
          "skills" => emp["skills"].to_s,
          "skill_list" => emp["skills"].to_s.split(",").map(&:strip).reject(&:empty?),
          "week_hours" => hrs,
          "overtime_hours" => ot_over_40,
          "is_overtime" => hrs > OVERTIME_THRESHOLD,
          "util_pct" => util_pct,
          "shifts" => emp_shifts_by_day[eid],
          "off" => off_by_emp_date[eid]
        }
      end

      min_target = depts.sum { |d| d["min_daily_staff"].to_i }
      coverage = days.map do |day|
        idx = day["index"]
        assg = daily_assigned[idx]
        {
          "index" => idx,
          "date" => day["date"],
          "dow" => day["dow"],
          "assigned" => assg,
          "open" => daily_open[idx],
          "target" => min_target,
          "shortfall" => [0, min_target - assg].max
        }
      end

      {
        "week_label" => week_label,
        "days" => days,
        "departments" => depts,
        "employees" => emp_rows,
        "open_shifts" => open_by_day,
        "coverage" => coverage,
        "summary" => {
          "assigned" => assigned_count,
          "published" => published_count,
          "draft" => draft_count,
          "open" => open_count,
          "total_hours" => total_hours.round(1),
          "overtime_hours" => total_overtime.round(1),
          "overtime_staff" => overtime_staff_count,
          "labor_cost" => total_cost.round(0).to_i,
          "total_budget" => depts.sum { |d| d["weekly_budget"].to_f }.round(0).to_i
        }
      }
    end

    def add_shift(employee_id:, department_id:, day_index:, start_time:, end_time:, shift_type:, status:, notes:)
      days = week_days
      d_idx = day_index.to_i
      raise Lyn::RpcError.new("Invalid day selected", 422) if d_idx < 0 || d_idx > 6
      day = days[d_idx]

      dept = table("departments").where("id", department_id.to_i).first
      raise Lyn::RpcError.new("Invalid department", 422) unless dept

      emp_id = employee_id.to_i
      final_emp_id = emp_id > 0 ? emp_id : nil
      final_status = final_emp_id.nil? ? "open" : (%w[published draft].include?(status.to_s) ? status.to_s : "draft")

      if final_emp_id
        emp = table("employees").where("id", final_emp_id).first
        raise Lyn::RpcError.new("Employee not found", 404) unless emp
        off = conn.query_one(
          "SELECT leave_type FROM time_off WHERE employee_id = ? AND status = 'approved' AND start_date <= ? AND end_date >= ? LIMIT 1;",
          [final_emp_id, day["date"], day["date"]]
        )
        if off
          raise Lyn::RpcError.new("#{emp['name']} has approved #{off['leave_type'].upcase} on #{day['label']}", 422)
        end
      end

      stype = %w[morning afternoon night].include?(shift_type.to_s) ? shift_type.to_s : "morning"
      table("shifts").insert(
        employee_id: final_emp_id,
        department_id: dept["id"].to_i,
        work_date: day["date"],
        day_index: d_idx,
        start_time: start_time.to_s.strip,
        end_time: end_time.to_s.strip,
        break_mins: 30,
        shift_type: stype,
        status: final_status,
        notes: notes.to_s.strip
      )
      Lyn::Live.notify("roster", { "action" => "add_shift" })
      week_roster_payload
    end

    def claim_open_shift(shift_id)
      user = active_user
      sh = table("shifts").where("id", shift_id.to_i).first
      raise Lyn::RpcError.new("Shift not found", 404) unless sh
      unless sh["employee_id"].nil? || sh["employee_id"].to_i == 0
        raise Lyn::RpcError.new("Shift has already been claimed", 422)
      end

      table("shifts").where("id", shift_id.to_i).update(
        employee_id: user["id"].to_i,
        status: "published"
      )
      Lyn::Live.notify("roster", { "action" => "claim_shift", "id" => shift_id.to_i })
      week_roster_payload
    end

    def unassign_shift(shift_id)
      sh = table("shifts").where("id", shift_id.to_i).first
      raise Lyn::RpcError.new("Shift not found", 404) unless sh

      table("shifts").where("id", shift_id.to_i).update(
        employee_id: nil,
        status: "open"
      )
      Lyn::Live.notify("roster", { "action" => "unassign_shift", "id" => shift_id.to_i })
      week_roster_payload
    end

    def delete_shift(shift_id)
      table("shifts").where("id", shift_id.to_i).delete
      Lyn::Live.notify("roster", { "action" => "delete_shift", "id" => shift_id.to_i })
      week_roster_payload
    end

    def publish_drafts!
      conn.execute("UPDATE shifts SET status = 'published' WHERE status = 'draft' AND employee_id IS NOT NULL;")
      Lyn::Live.notify("roster", { "action" => "publish_drafts" })
      week_roster_payload
    end

    def requests_payload
      user = active_user
      swaps = conn.query(
        "SELECT sr.id, sr.shift_id, sr.reason, sr.status, sr.reviewed_by, sr.created_at, " \
        "req.name AS requester_name, COALESCE(tgt.name, 'Open Pool') AS target_name, " \
        "sh.work_date, sh.start_time, sh.end_time, d.code AS dept_code, d.color AS dept_color " \
        "FROM swap_requests sr " \
        "JOIN employees req ON req.id = sr.requester_id " \
        "LEFT JOIN employees tgt ON tgt.id = sr.target_employee_id " \
        "JOIN shifts sh ON sh.id = sr.shift_id " \
        "JOIN departments d ON d.id = sh.department_id " \
        "ORDER BY CASE sr.status WHEN 'pending' THEN 0 ELSE 1 END, sr.id DESC;"
      )
      time_offs = conn.query(
        "SELECT t.id, t.employee_id, t.start_date, t.end_date, t.leave_type, t.reason, t.status, t.reviewed_by, " \
        "e.name AS employee_name, d.code AS dept_code, d.color AS dept_color " \
        "FROM time_off t " \
        "JOIN employees e ON e.id = t.employee_id " \
        "JOIN departments d ON d.id = e.department_id " \
        "ORDER BY CASE t.status WHEN 'pending' THEN 0 ELSE 1 END, t.id DESC;"
      )
      my_shifts = conn.query(
        "SELECT sh.id, sh.work_date, sh.start_time, sh.end_time, d.code AS dept_code " \
        "FROM shifts sh JOIN departments d ON d.id = sh.department_id " \
        "WHERE sh.employee_id = ? ORDER BY sh.day_index ASC, sh.start_time ASC;",
        [user["id"].to_i]
      ).map do |sh|
        {
          "id" => sh["id"].to_i,
          "label" => "#{sh['work_date']} · #{sh['start_time']}–#{sh['end_time']} (#{sh['dept_code']})"
        }
      end
      peers = conn.query(
        "SELECT e.id, e.name, e.title, d.code AS dept_code FROM employees e " \
        "JOIN departments d ON d.id = e.department_id WHERE e.active = 1 AND e.id != ? ORDER BY e.name ASC;",
        [user["id"].to_i]
      )
      p_count = swaps.count { |s| s["status"] == "pending" } + time_offs.count { |o| o["status"] == "pending" }

      {
        "swaps" => swaps,
        "time_off" => time_offs,
        "my_shifts" => my_shifts,
        "peers" => peers,
        "pending_count" => p_count
      }
    end

    def review_swap(id, decision)
      user = active_user
      unless %w[manager lead].include?(user["role"])
        raise Lyn::RpcError.new("Only Managers or Leads can approve or reject swaps", 403)
      end
      clean = %w[approved rejected].include?(decision.to_s) ? decision.to_s : nil
      raise Lyn::RpcError.new("Invalid decision", 422) unless clean

      sr = table("swap_requests").where("id", id.to_i).first
      raise Lyn::RpcError.new("Swap request not found", 404) unless sr

      table("swap_requests").where("id", id.to_i).update(status: clean, reviewed_by: user["name"])
      if clean == "approved"
        if sr["target_employee_id"] && sr["target_employee_id"].to_i > 0
          table("shifts").where("id", sr["shift_id"].to_i).update(
            employee_id: sr["target_employee_id"].to_i,
            status: "published"
          )
        else
          table("shifts").where("id", sr["shift_id"].to_i).update(
            employee_id: nil,
            status: "open"
          )
        end
      end
      Lyn::Live.notify("roster", { "action" => "review_swap" })
      Lyn::Live.notify("roster_requests", { "action" => "review_swap", "id" => id.to_i })
      requests_payload
    end

    def review_time_off(id, decision)
      user = active_user
      unless %w[manager lead].include?(user["role"])
        raise Lyn::RpcError.new("Only Managers or Leads can approve or reject time off", 403)
      end
      clean = %w[approved rejected].include?(decision.to_s) ? decision.to_s : nil
      raise Lyn::RpcError.new("Invalid decision", 422) unless clean

      rec = table("time_off").where("id", id.to_i).first
      raise Lyn::RpcError.new("Time-off request not found", 404) unless rec

      table("time_off").where("id", id.to_i).update(status: clean, reviewed_by: user["name"])
      Lyn::Live.notify("roster", { "action" => "review_time_off" })
      Lyn::Live.notify("roster_requests", { "action" => "review_time_off", "id" => id.to_i })
      requests_payload
    end

    def create_swap(shift_id:, target_employee_id:, reason:)
      user = active_user
      sh = table("shifts").where("id", shift_id.to_i).first
      raise Lyn::RpcError.new("Select a shift to swap", 422) unless sh
      txt = reason.to_s.strip
      raise Lyn::RpcError.new("Please provide a short reason", 422) if txt.length < 3

      tgt = target_employee_id.to_i > 0 ? target_employee_id.to_i : nil
      table("swap_requests").insert(
        shift_id: sh["id"].to_i,
        requester_id: user["id"].to_i,
        target_employee_id: tgt,
        reason: txt,
        status: "pending",
        reviewed_by: nil,
        created_at: Time.now.utc.iso8601
      )
      Lyn::Live.notify("roster_requests", { "action" => "create_swap" })
      requests_payload
    end

    def create_time_off(start_date:, end_date:, leave_type:, reason:)
      user = active_user
      sd = start_date.to_s.strip
      ed = end_date.to_s.strip
      txt = reason.to_s.strip
      raise Lyn::RpcError.new("Start and end dates are required", 422) if sd.empty? || ed.empty?
      raise Lyn::RpcError.new("End date must be on or after start date", 422) if ed < sd
      raise Lyn::RpcError.new("Please provide a short reason", 422) if txt.length < 3

      ltype = %w[pto sick unpaid].include?(leave_type.to_s) ? leave_type.to_s : "pto"
      table("time_off").insert(
        employee_id: user["id"].to_i,
        start_date: sd,
        end_date: ed,
        leave_type: ltype,
        reason: txt,
        status: "pending",
        reviewed_by: nil,
        created_at: Time.now.utc.iso8601
      )
      Lyn::Live.notify("roster_requests", { "action" => "create_time_off" })
      requests_payload
    end

    def add_employee(name:, email:, department_id:, role:, title:, hourly_rate:, skills:)
      user = active_user
      unless %w[manager lead].include?(user["role"])
        raise Lyn::RpcError.new("Only Managers or Leads can add staff members", 403)
      end
      clean_name = name.to_s.strip
      clean_email = email.to_s.strip.downcase
      clean_title = title.to_s.strip
      raise Lyn::RpcError.new("Full name is required", 422) if clean_name.length < 2
      raise Lyn::RpcError.new("Valid email is required", 422) unless clean_email.include?("@")
      raise Lyn::RpcError.new("Job title is required", 422) if clean_title.length < 2

      clean_role = %w[manager lead staff].include?(role.to_s) ? role.to_s : "staff"
      rate = hourly_rate.to_f
      rate = 34.0 if rate < 15.0

      table("employees").insert(
        department_id: department_id.to_i,
        name: clean_name,
        email: clean_email,
        role: clean_role,
        title: clean_title,
        hourly_rate: rate,
        max_hours_week: 40,
        skills: skills.to_s.strip,
        active: 1
      )
      Lyn::Live.notify("roster", { "action" => "add_employee" })
      week_roster_payload
    end

    private

    def time_to_mins(hhmm)
      m = /\A(\d{1,2}):(\d{2})\z/.match(hhmm.to_s.strip)
      return 0 unless m
      [[m[1].to_i, 23].min, 0].max * 60 + [[m[2].to_i, 59].min, 0].max
    end

    def initials_for(name)
      parts = name.to_s.split(/\s+/).reject(&:empty?)
      return "SG" if parts.empty?
      return parts[0][0, 2].upcase if parts.length == 1
      "#{parts[0][0]}#{parts[-1][0]}".upcase
    end

    def format_persona(r)
      return nil unless r
      {
        "id" => r["id"].to_i,
        "name" => r["name"].to_s,
        "initials" => initials_for(r["name"].to_s),
        "email" => r["email"].to_s,
        "role" => r["role"].to_s,
        "title" => r["title"].to_s,
        "dept_code" => r["dept_code"].to_s,
        "dept_color" => r["dept_color"].to_s
      }
    end

    def migrate_and_seed_unlocked!
      c = Lyn::Db.connection(DB_NAME)
      c.execute(<<~SQL)
        CREATE TABLE IF NOT EXISTS app_state (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS departments (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          code TEXT NOT NULL UNIQUE,
          name TEXT NOT NULL,
          color TEXT NOT NULL,
          min_daily_staff INTEGER NOT NULL DEFAULT 2,
          weekly_budget REAL NOT NULL DEFAULT 5000.0
        );
        CREATE TABLE IF NOT EXISTS employees (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          department_id INTEGER NOT NULL,
          name TEXT NOT NULL,
          email TEXT NOT NULL UNIQUE,
          role TEXT NOT NULL DEFAULT 'staff',
          title TEXT NOT NULL,
          hourly_rate REAL NOT NULL DEFAULT 36.0,
          max_hours_week INTEGER NOT NULL DEFAULT 40,
          skills TEXT NOT NULL DEFAULT '',
          active INTEGER NOT NULL DEFAULT 1
        );
        CREATE TABLE IF NOT EXISTS shifts (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          employee_id INTEGER,
          department_id INTEGER NOT NULL,
          work_date TEXT NOT NULL,
          day_index INTEGER NOT NULL,
          start_time TEXT NOT NULL,
          end_time TEXT NOT NULL,
          break_mins INTEGER NOT NULL DEFAULT 30,
          shift_type TEXT NOT NULL DEFAULT 'morning',
          status TEXT NOT NULL DEFAULT 'published',
          notes TEXT NOT NULL DEFAULT ''
        );
        CREATE TABLE IF NOT EXISTS swap_requests (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          shift_id INTEGER NOT NULL,
          requester_id INTEGER NOT NULL,
          target_employee_id INTEGER,
          reason TEXT NOT NULL,
          status TEXT NOT NULL DEFAULT 'pending',
          reviewed_by TEXT,
          created_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS time_off (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          employee_id INTEGER NOT NULL,
          start_date TEXT NOT NULL,
          end_date TEXT NOT NULL,
          leave_type TEXT NOT NULL DEFAULT 'pto',
          reason TEXT NOT NULL,
          status TEXT NOT NULL DEFAULT 'pending',
          reviewed_by TEXT,
          created_at TEXT NOT NULL
        );
      SQL

      existing = c.query_one("SELECT COUNT(*) AS cnt FROM departments;")
      return if existing && existing["cnt"].to_i > 0

      mon = monday_of
      day_iso = ->(off) { (mon + off).iso8601 }
      now = Time.now.utc.iso8601

      c.execute(<<~SQL)
        INSERT INTO departments (id, code, name, color, min_daily_staff, weekly_budget) VALUES
          (1, 'ER',   'Emergency Room', '#dc2626', 3, 7200.0),
          (2, 'ICU',  'Intensive Care', '#4f46e5', 2, 6400.0),
          (3, 'PEDS', 'Pediatrics',     '#0ea5e9', 2, 4800.0),
          (4, 'SURG', 'Surgery',        '#059669', 2, 6900.0);

        INSERT INTO employees (id, department_id, name, email, role, title, hourly_rate, max_hours_week, skills, active) VALUES
          (1,  1, 'Elena Vance',   'elena@shiftgrid.med',  'manager', 'Operations Manager',   52.0, 40, 'ACLS,Triage,Scheduling', 1),
          (2,  1, 'Marcus Reyes',  'marcus@shiftgrid.med', 'lead',    'ER Charge Nurse',      44.0, 40, 'ACLS,Trauma,PALS', 1),
          (3,  1, 'Priya Nair',    'priya@shiftgrid.med',  'staff',   'ER Registered Nurse',  38.0, 40, 'ACLS,Triage,IV', 1),
          (4,  1, 'Devon Brooks',  'devon@shiftgrid.med',  'staff',   'Trauma Paramedic',     33.0, 40, 'BLS,Trauma,Airway', 1),
          (5,  2, 'Hannah Lind',   'hannah@shiftgrid.med', 'lead',    'ICU Lead RN',          46.0, 40, 'CCRN,Ventilator,ACLS', 1),
          (6,  2, 'Kenji Sato',    'kenji@shiftgrid.med',  'staff',   'Critical Care RN',     41.0, 40, 'CCRN,Hemodynamics', 1),
          (7,  3, 'Sofia Morales', 'sofia@shiftgrid.med',  'staff',   'Pediatric RN',         37.0, 40, 'PALS,NICU,Triage', 1),
          (8,  3, 'Amara Okafor',  'amara@shiftgrid.med',  'lead',    'Pediatrics Charge RN', 43.0, 40, 'PALS,FamilyCare', 1),
          (9,  4, 'Claire Chen',   'claire@shiftgrid.med', 'lead',    'OR Scrub Lead',        49.0, 40, 'CNOR,Orthopedics', 1),
          (10, 4, 'Mateo Silva',   'mateo@shiftgrid.med',  'staff',   'Surgical Tech',        34.0, 40, 'SterileCore,OR-Prep', 1);

        INSERT INTO app_state (key, value) VALUES
          ('active_employee_id', '1'),
          ('theme', 'light');

        INSERT INTO shifts (id, employee_id, department_id, work_date, day_index, start_time, end_time, break_mins, shift_type, status, notes) VALUES
          (1,  1, 1, '#{day_iso.call(0)}', 0, '07:00', '15:30', 30, 'morning',   'published', 'Shift ops briefing'),
          (2,  1, 1, '#{day_iso.call(1)}', 1, '07:00', '15:30', 30, 'morning',   'published', 'Staffing audit'),
          (3,  1, 1, '#{day_iso.call(2)}', 2, '08:00', '16:30', 30, 'morning',   'published', 'Clinical floor'),
          (4,  1, 1, '#{day_iso.call(3)}', 3, '07:00', '15:30', 30, 'morning',   'draft',     'Coverage review'),

          (5,  2, 1, '#{day_iso.call(0)}', 0, '07:00', '19:30', 30, 'morning',   'published', '12h Trauma Lead'),
          (6,  2, 1, '#{day_iso.call(1)}', 1, '07:00', '19:30', 30, 'morning',   'published', '12h Trauma Lead'),
          (7,  2, 1, '#{day_iso.call(2)}', 2, '07:00', '19:30', 30, 'morning',   'published', '12h ER Intake'),
          (8,  2, 1, '#{day_iso.call(4)}', 4, '07:00', '15:30', 30, 'morning',   'draft',     'Overtime coverage'),

          (9,  3, 1, '#{day_iso.call(0)}', 0, '15:00', '23:30', 30, 'afternoon', 'published', 'Evening triage'),
          (10, 3, 1, '#{day_iso.call(2)}', 2, '15:00', '23:30', 30, 'afternoon', 'published', 'Evening triage'),
          (11, 3, 1, '#{day_iso.call(3)}', 3, '15:00', '23:30', 30, 'afternoon', 'published', 'Acute bay'),
          (12, 3, 1, '#{day_iso.call(5)}', 5, '07:00', '15:30', 30, 'morning',   'draft',     'Weekend ER'),

          (13, 4, 1, '#{day_iso.call(0)}', 0, '23:00', '07:30', 30, 'night',     'published', 'Night ER bay'),
          (14, 4, 1, '#{day_iso.call(2)}', 2, '23:00', '07:30', 30, 'night',     'published', 'Night ER bay'),
          (15, 4, 1, '#{day_iso.call(4)}', 4, '23:00', '07:30', 30, 'night',     'draft',     'Night trauma'),

          (16, 5, 2, '#{day_iso.call(0)}', 0, '07:00', '19:30', 30, 'morning',   'published', 'ICU Bed 1-6'),
          (17, 5, 2, '#{day_iso.call(2)}', 2, '07:00', '19:30', 30, 'morning',   'published', 'Ventilator rounds'),
          (18, 5, 2, '#{day_iso.call(4)}', 4, '07:00', '19:30', 30, 'morning',   'published', 'ICU Lead'),
          (19, 5, 2, '#{day_iso.call(6)}', 6, '07:00', '15:30', 30, 'morning',   'draft',     'Sunday ICU OT'),

          (20, 6, 2, '#{day_iso.call(1)}', 1, '19:00', '07:30', 30, 'night',     'published', 'ICU Night'),
          (21, 6, 2, '#{day_iso.call(3)}', 3, '19:00', '07:30', 30, 'night',     'published', 'ICU Night'),
          (22, 6, 2, '#{day_iso.call(5)}', 5, '19:00', '07:30', 30, 'night',     'draft',     'Weekend Night ICU'),

          (23, 7, 3, '#{day_iso.call(0)}', 0, '08:00', '16:30', 30, 'morning',   'published', 'Peds ward A'),
          (24, 7, 3, '#{day_iso.call(1)}', 1, '08:00', '16:30', 30, 'morning',   'published', 'Peds ward A'),
          (25, 7, 3, '#{day_iso.call(3)}', 3, '08:00', '16:30', 30, 'morning',   'draft',     'Outpatient Peds'),

          (26, 8, 3, '#{day_iso.call(1)}', 1, '13:00', '21:30', 30, 'afternoon', 'published', 'Peds evening'),
          (27, 8, 3, '#{day_iso.call(2)}', 2, '08:00', '16:30', 30, 'morning',   'published', 'NICU handover'),
          (28, 8, 3, '#{day_iso.call(4)}', 4, '08:00', '16:30', 30, 'morning',   'draft',     'Peds floor'),

          (29, 9, 4, '#{day_iso.call(0)}', 0, '06:30', '15:00', 30, 'morning',   'published', 'OR Suite 1'),
          (30, 9, 4, '#{day_iso.call(1)}', 1, '06:30', '15:00', 30, 'morning',   'published', 'Ortho cases'),
          (31, 9, 4, '#{day_iso.call(2)}', 2, '06:30', '15:00', 30, 'morning',   'published', 'OR Suite 2'),
          (32, 9, 4, '#{day_iso.call(4)}', 4, '06:30', '15:00', 30, 'morning',   'draft',     'Cardiac block'),

          (33, 10, 4, '#{day_iso.call(0)}', 0, '07:00', '15:30', 30, 'morning',  'published', 'Sterile tray prep'),
          (34, 10, 4, '#{day_iso.call(2)}', 2, '07:00', '15:30', 30, 'morning',  'published', 'OR Suite 1'),
          (35, 10, 4, '#{day_iso.call(3)}', 3, '07:00', '15:30', 30, 'morning',  'draft',     'Post-op support'),

          (36, NULL, 1, '#{day_iso.call(2)}', 2, '15:00', '23:30', 30, 'afternoon', 'open', 'Urgent ER triage gap'),
          (37, NULL, 2, '#{day_iso.call(5)}', 5, '07:00', '19:30', 30, 'morning',   'open', 'Saturday ICU float'),
          (38, NULL, 3, '#{day_iso.call(4)}', 4, '13:00', '21:30', 30, 'afternoon', 'open', 'Peds evening ward'),
          (39, NULL, 4, '#{day_iso.call(3)}', 3, '06:30', '15:00', 30, 'morning',   'open', 'OR Suite 3 assist');

        INSERT INTO time_off (employee_id, start_date, end_date, leave_type, reason, status, reviewed_by, created_at) VALUES
          (10, '#{day_iso.call(5)}', '#{day_iso.call(6)}', 'pto',  'Family wedding out of town',  'approved', 'Elena Vance', '#{now}'),
          (7,  '#{day_iso.call(5)}', '#{day_iso.call(6)}', 'pto',  'Weekend family visit',        'pending',  NULL,          '#{now}'),
          (6,  '#{day_iso.call(6)}', '#{day_iso.call(6)}', 'sick', 'Follow-up dental procedure',  'pending',  NULL,          '#{now}');

        INSERT INTO swap_requests (shift_id, requester_id, target_employee_id, reason, status, reviewed_by, created_at) VALUES
          (11, 3, 4, 'Childcare conflict Thursday evening', 'pending', NULL, '#{now}'),
          (26, 8, 7, 'Pediatric certification seminar',     'pending', NULL, '#{now}');
      SQL
    end
  end
end

RosterStore.setup!
