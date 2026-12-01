FactoryBot.define do
  factory :triage_file do
    triage_run
    name { "test.patch" }
    kind { "test_patch" }
    body { "x" }
    byte_size { 1 }
  end
end
