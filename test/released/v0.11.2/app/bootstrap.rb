# Runs once per process (lynr serve, lynr migrate, lynr queue:work)
Lyn::Env.load(File.join(__dir__, ".env")) if File.exist?(File.join(__dir__, ".env"))
Lyn::Db.connect(File.expand_path("storage/app.sqlite3", __dir__), wal: true, foreign_keys: true)
Lyn::Queue.use_database
Lyn::Live.use_database
Lyn::Queue.use_database
Lyn::Live.use_database
Lyn::Live.channel("orders") { true }
Lyn::Queue.define("invoice", max_attempts: 2) do |payload, job|
  raise "No paper for #{payload["order"]}" if payload["order"] == 3
  job.progress(100, "Sent")
  Lyn::Db.table("sent").insert("order_id" => payload["order"])
end
