Lyn::Db.migration do
  up do |schema|
    schema.create("users") do |t|
      t.id
      t.string("email").unique
      t.string("password_hash")
      t.string("role", 40).default("member")
      t.timestamps
    end
  end

  down { |schema| schema.drop("users") }
end
