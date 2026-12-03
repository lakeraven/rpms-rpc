# frozen_string_literal: true

# Live run of the rpms-rpc READ API against ONE backend, for `rake rpc:live` (rpms-rpc#270).
# Ported from cloud-rpms scripts/shared/rpms-rpc-live.rb (the application-level driver).
#
# READ-ONLY by construction: the catalogue below names only methods that list, find or
# summarize. Nothing that files, locks, signs, sends or registers is called.
#
# Verdicts come from the WIRE, not from the API's return value: an API method may rescue or
# reshape what the client raised, so its return value alone cannot say what the broker answered.
# (CiaClient#call_rpc once flattened a broker error reply to text, #195; parse_cia_reply now
# raises on the \x01 flag.) Each raw reply is classified by RpmsRpc::CiaClient.reply_shape:
# \x00 -> data, unless a row is an M error the read wrote as data; \x01 -> broker error;
# no flag -> no data (SNDEOD).
#
# One broker connection at a time; a dropped or desynced session is closed and signed on again.
# The access and verify codes are read from the environment and never written anywhere.
#
# Env: BACKEND (the release tag of the build the broker runs, bcer-9.0-20261130-3607119-iris: recorded in the file,
#      and its engine names the file), BROKER_HOST, BROKER_PORT,
#      ROLE (the test role the run signs on as, README, Test roles; the run is recorded under it),
#      RPMS_ACCESS, RPMS_VERIFY (optional: the pair, when the target's differs from the role's published one;
#      ROLE=operator needs RPMS_VERIFY),
#      RPMS_CONTEXT (optional option to bind), VISTA_RPC_TIMEOUT (the client's read timeout, default
#      30 s), CASE_TIMEOUT (default 45 s, and at least the read timeout plus 15), DFN (optional),
#      EVIDENCE (optional: the file to write; default data/rpc_coverage/live/<engine>.<ROLE>.json, which the run
#      replaces: the file is the latest run, and git keeps the ones before it),
#      CASES (optional: a file to write one JSON line per case to: the case, its verdict, its error, the role and
#      each RPC it sent with the reply kind; the openrpms release gate builds its per-RPC record from it)
#
# The run is refused, and writes no evidence, unless the account the pair signs on as is the role's
# (its NEW PERSON name) and holds XUPROGMODE exactly when the role's row says so.
require "json"
require "date"
require "fileutils"
require "time"
require "timeout"

LIB = File.expand_path("../../lib", __dir__)
$LOAD_PATH.unshift(LIB)
require "rpms_rpc/version"
require "rpms_rpc/cia_client"
require "rpms_rpc/mappings"
Dir[File.join(LIB, "rpms_rpc/api/*.rb")].each { |f| require f }
require "rpms_rpc/api/behavioral_health/encounters"
require "rpms_rpc/api/behavioral_health/reference"
require_relative "rpc_coverage"
require_relative "wire_trace"

BACKEND = ENV.fetch("BACKEND")
ENGINE = RpcCoverage.engine_of(BACKEND)
abort("!! BACKEND=#{BACKEND.inspect} is not a release tag (bcer-<version>-<yyyymmdd>-<commit>-<ydb|iris>); no evidence written") unless ENGINE
begin
  ROLE = RpcCoverage.run_role(ENV)
  ACCESS, VERIFY = RpcCoverage.sign_on_pair(ROLE, ENV)
rescue RpcCoverage::Error => e
  abort("!! #{e.message}; no evidence written")
end
HOST = ENV.fetch("BROKER_HOST", "127.0.0.1")
PORT = Integer(ENV.fetch("BROKER_PORT"))
READ_TIMEOUT = RpcCoverage.read_timeout(ENV)
CASE_TIMEOUT = RpcCoverage.case_timeout(ENV, read: READ_TIMEOUT)
# Context option to bind after sign-on. Unset = stay on the option the client signed on under
# (RpmsRpc::CiaClient::SIGNON_CONTEXT). A user holding XUPROGMODE bypasses the context check
# either way (CIANBACT), so only a run as a role other than the operator measures context gating (#263).
CONTEXT = ENV["RPMS_CONTEXT"].to_s.empty? ? nil : ENV["RPMS_CONTEXT"]

WireTrace = RpcCoverage::WireTrace
RpmsRpc::CiaClient.prepend(WireTrace)

# Back-to-back connections through an SSM tunnel are flaky (the broker side closes the
# first frame of a fresh socket now and then), so a sign-on is retried with backoff.
def sign_on(tries: 5)
  attempt = 0
  begin
    attempt += 1
    c = RpmsRpc::CiaClient.new(host: HOST, port: PORT, timeout: READ_TIMEOUT)
    c.connect
    c.authenticate(ACCESS, VERIFY)
    c.create_context(CONTEXT) if CONTEXT
    RpmsRpc.configure { |cfg| cfg.client = c }
    $signons = ($signons || 0) + 1
    c
  rescue RpmsRpc::Client::ConnectionError, IOError, SystemCallError
    raise if attempt >= tries

    sleep(2 * attempt)
    retry
  end
end

def alive?(c)
  c.connected? && c.authenticated?
end

# Bytes still on the socket after a call has returned mean the client stopped reading that
# reply early. The CIA reply has no length, only the EOD byte, and a reply that EMBEDS \x1e
# (a global array: BSDX scheduling, found 2026-09-23, rpms-rpc#254) leaves the tail unread.
# The next call then reads that tail as its reply, and every later reply on the session is the
# previous call's. So: look after every case, name the case, and reconnect.
def leftover_bytes(c, wait: 0.3)
  sock = c.instance_variable_get(:@socket)
  return "" unless sock
  buf = +""
  deadline = Time.now + wait
  while Time.now < deadline
    begin
      buf << sock.read_nonblock(65_536)
    rescue IO::WaitReadable
      sleep 0.05
    rescue IOError, SystemCallError # EOFError is an IOError
      break
    end
  end
  buf
end

def shape(v)
  case v
  when nil then "nil"
  when Array then "Array[#{v.size}]"
  when Hash then "Hash{#{v.size}}"
  when String then "String(#{v.size})"
  when true, false then v.to_s
  else v.class.name
  end
end

def first_ien(list, *keys)
  Array(list).each do |row|
    next unless row.is_a?(Hash)
    keys.each { |k| return row[k].to_s if row[k].to_s =~ /\A\d+(\.\d+)?\z/ && row[k].to_f.positive? }
  end
  nil
end

client = sign_on
# Who signed on, read before anything is recorded: the account's NEW PERSON name, from sign-on, and
# whether it holds XUPROGMODE. ORWU HASKEY is read as reply LINES: call_rpc's printable() keeps the
# sequence echo, so Authentication.has_security_key? reads "5 1" as not-held over CIA. A dropped
# session is signed on again and asked again rather than read as "not held".
haskey_tries = 0
progmode = begin
  haskey_tries += 1
  RpcCoverage.holds_progmode?(client.call_rpc_lines("ORWU HASKEY", "XUPROGMODE"))
rescue RpmsRpc::Client::ConnectionError, IOError, SystemCallError => e
  abort("!! ORWU HASKEY XUPROGMODE did not answer (#{e.class}); who signed on is unknown, no evidence written") if haskey_tries >= 2
  client = sign_on
  retry
end
if (problem = RpcCoverage.signed_on_problem(ROLE, user: client.signon_user, holds_progmode: progmode))
  abort("!! #{problem}; no evidence written")
end
EVIDENCE = ENV["EVIDENCE"].to_s.empty? ? RpcCoverage.evidence_path(RpcCoverage::EVIDENCE_DIR, ENGINE, ROLE.name) : ENV["EVIDENCE"]
WireTrace.log.clear
duz = client.duz.to_s
ctx = { duz: duz }
results = []
today = Date.today
year_ago = today - 365

run = lambda do |name, &blk|
  client = sign_on unless alive?(client)
  WireTrace.log.clear
  started = Time.now
  value = nil
  error = nil
  begin
    Timeout.timeout(CASE_TIMEOUT) { value = blk.call }
  # One case must not end the run: StandardError covers Timeout::Error and every broker/client error,
  # and NotImplementedError (a ScriptError) is what the clients raise for an unsupported path. Interrupt
  # and SystemExit are left alone, so Ctrl-C still stops a live run.
  rescue StandardError, NotImplementedError => e
    error = "#{e.class}: #{e.message}"[0, 200]
  end
  wire = WireTrace.log.dup
  dropped = !alive?(client)
  stray = dropped ? "" : leftover_bytes(client)
  verdict =
    if !stray.empty? then "stream-desync"
    elsif wire.any? { |w| w[:reply] == :transport_error } || dropped then "session-dropped"
    elsif wire.empty? then (error ? "raised-before-wire" : "no-rpc")
    elsif wire.any? { |w| w[:reply] == :malformed } then "malformed-reply"
    elsif wire.any? { |w| w[:reply] == :error } then "broker-error"
    elsif error then "client-error"
    elsif wire.all? { |w| w[:reply] == :no_data } then "no-data"
    else "ok"
    end
  row = { case: name, verdict: verdict, result: shape(value), error: error,
         secs: (Time.now - started).round(2), wire: wire }
  unless stray.empty?
    row[:stray_bytes] = stray.bytesize
    error = "#{stray.bytesize} byte(s) left unread on the socket; reconnecting"
    row[:error] = error
    begin
      client.disconnect
    rescue StandardError
      nil
    end
  end
  results << row
  printf("%-16s %-52s %-24s %s\n", verdict, name, row[:result],
         (error || wire.find { |w| w[:reply] == :error }&.dig(:detail)).to_s[0, 100])
  client = sign_on unless alive?(client)
  value
end

puts "role: #{ROLE.name} (#{ROLE.account}; XUPROGMODE #{progmode ? 'held' : 'not held'})"
puts "context: #{CONTEXT || "#{RpmsRpc::CiaClient::SIGNON_CONTEXT} (sign-on)"}"
puts "signed on: DUZ=#{duz} user=#{client.respond_to?(:signon_user) ? client.signon_user : '?'}"

# --- discovery: resolve real IENs from the stack before the per-method cases -----------------
pts = run.call("Patient.search(\"A\")") { RpmsRpc::Patient.search("A") }
ctx[:dfn] = ENV["DFN"] || first_ien(pts, :dfn, :ien, :id) || "1"
puts "using DFN=#{ctx[:dfn]}"

visits = run.call("Encounter.for_patient") { RpmsRpc::Encounter.for_patient(ctx[:dfn]) }
ctx[:visit] = first_ien(visits, :visit_ien, :ien, :id)
ctx[:visit_dfn] = ctx[:dfn] if ctx[:visit]
# Encounter.for_patient lists no visit for the demo patients, so the visit-scoped reads take the first VISIT (#9000010)
# on file and its patient (.05): each visit read answers only for a visit of the patient it is asked about.
unless ctx[:visit]
  on_file = run.call("DdrFileman.lister(VISIT)") { RpmsRpc::DdrFileman.lister(file: "9000010", fields: ".05", flags: "IP", max: "1") }
  entry = Array(on_file && on_file[:entries]).find { |e| e[:pieces].first.to_s.match?(/\A[1-9]\d*\z/) }
  ctx[:visit], ctx[:visit_dfn] = entry[:ien], entry[:pieces].first if entry
end
# VueCentric's visit list (BEHOENCX VISITLST) gives the discovered patient's own visit, for the read of its providers.
own_visits = run.call("Encounter.visits") { RpmsRpc::Encounter.visits(ctx[:dfn]) }
ctx[:own_visit] = first_ien(own_visits, :visit_ien)
# The signed-on user's first alert, for the read of its message.
alerts = run.call("Notifications.inbox") { RpmsRpc::Notifications.inbox }
ctx[:alert] = Array(alerts).map { |a| a[:alert_id].to_s }.find { |id| !id.empty? }
notes = run.call("ProgressNote.list") { RpmsRpc::ProgressNote.list(ctx[:dfn]) }
ctx[:note] = first_ien(notes, :ien, :note_ien, :id)
ctx[:note_dfn] = ctx[:dfn] if ctx[:note]
# The discovered demo patient has no signed note, so then the note reads take the first TIU DOCUMENT (#8925) on file and its
# patient (.02): the PCE reads answer only for a note of the patient they are asked about.
unless ctx[:note]
  on_file = run.call("DdrFileman.lister(TIU DOCUMENT)") { RpmsRpc::DdrFileman.lister(file: "8925", fields: ".02", flags: "IP", max: "1") }
  document = Array(on_file && on_file[:entries]).find { |e| e[:pieces].first.to_s.match?(/\A[1-9]\d*\z/) }
  ctx[:note], ctx[:note_dfn] = document[:ien], document[:pieces].first if document
end
# The note's title, for the title reads the note editor makes.
ctx[:title] = run.call("ProgressNote.title_ien") { RpmsRpc::ProgressNote.title_ien(ctx[:note_dfn], ctx[:note]) } if ctx[:note]
orders = run.call("Order.list") { RpmsRpc::Order.list(ctx[:dfn]) }
ctx[:order] = first_ien(orders, :ien, :order_ien, :id)
# Order.summaries takes ORDER (#100) ids: the discovered patient's first order, or when it has none the first order on file.
ctx[:any_order] = ctx[:order]
ctx[:any_order_dfn] = ctx[:dfn] if ctx[:any_order]
# Each order read answers only for an order on its patient's list, so the first order on file comes with its patient (.02).
unless ctx[:any_order]
  on_file = run.call("DdrFileman.lister(ORDER)") { RpmsRpc::DdrFileman.lister(file: "100", fields: ".02", flags: "IP", max: "1") }
  entry = Array(on_file && on_file[:entries]).find { |e| e[:pieces].first.to_s.end_with?(";DPT(") }
  ctx[:any_order], ctx[:any_order_dfn] = entry[:ien], entry[:pieces].first.split(";").first if entry
end
# The release-event read takes the first delayed event of the order's patient.
if ctx[:any_order]
  events = run.call("Order.delayed_events(any order's patient)") { RpmsRpc::Order.delayed_events(ctx[:any_order_dfn]) }
  ctx[:patient_event] = Array(events).first&.dig(:event_ien)
end
# Consult.find reads a request only when its patient's list gives it. The discovered demo patient has no consult, so then
# the consult reads take the first REQUEST/CONSULTATION (#123) on file and its patient (.02).
consults = run.call("Consult.for_patient") { RpmsRpc::Consult.for_patient(ctx[:dfn]) }
ctx[:consult] = first_ien(consults, :ien)
ctx[:consult_dfn] = ctx[:dfn] if ctx[:consult]
unless ctx[:consult]
  on_file = run.call("DdrFileman.lister(REQUEST/CONSULTATION)") { RpmsRpc::DdrFileman.lister(file: "123", fields: ".02", flags: "IP", max: "1") }
  request = Array(on_file && on_file[:entries]).find { |e| e[:pieces].first.to_s.match?(/\A[1-9]\d*\z/) }
  ctx[:consult], ctx[:consult_dfn] = request[:ien], request[:pieces].first if request
end
# The consult dialog's service reads take the first service the tree lists under ALL SERVICES.
services = run.call("Consult.services") { RpmsRpc::Consult.services }
ctx[:consult_service] = Array(services).find { |s| s[:parent_ien] }&.dig(:ien)
# The lab reads take the discovered patient when it has LAB DATA (#63). The demo patient it finds has none, so then they
# take the patient of the first #63 entry on file whose parent file (.02) is PATIENT (#2).
lab_range = run.call("Lab.result_date_range") { RpmsRpc::Lab.result_date_range(ctx[:dfn]) }
ctx[:lab_dfn] = ctx[:dfn] if lab_range && lab_range[:newest]
unless ctx[:lab_dfn]
  on_file = run.call("DdrFileman.lister(LAB DATA)") do
    RpmsRpc::DdrFileman.lister(file: "63", fields: ".02;.03", flags: "IP", max: "1", screen: "I $P($G(^LR(Y,0)),U,2)=2")
  end
  ctx[:lab_dfn] = Array(on_file && on_file[:entries]).map { |e| e[:pieces][1].to_s }.find { |dfn| dfn.match?(/\A[1-9]\d*\z/) }
end
probs = run.call("Problem.for_patient") { RpmsRpc::Problem.for_patient(ctx[:dfn]) }
ctx[:problem] = first_ien(probs, :ien, :id)
# The duplicate check takes a SNOMED CT concept the patient's integrated list (BGOPROB GET) holds. When it holds none
# (the discovered demo patient's problems carry no concept), it takes the first PROBLEM (#9000011) on file that carries one.
integrated = run.call("Problem.integrated") { RpmsRpc::Problem.integrated(ctx[:dfn]) }
ctx[:snomed] = Array(integrated).map { |p| p[:snomed_concept].to_s }.find { |c| c.match?(/\A[1-9]\d{5,17}\z/) }
unless ctx[:snomed]
  coded = run.call("DdrFileman.lister(PROBLEM)") do
    RpmsRpc::DdrFileman.lister(file: "9000011", fields: "80001", flags: "IP", max: "1", screen: "I $P($G(^AUPNPROB(Y,800)),U)]\"\"")
  end
  ctx[:snomed] = Array(coded && coded[:entries]).map { |e| e[:pieces].first.to_s }.find { |c| c.match?(/\A[1-9]\d{5,17}\z/) }
end
# An outpatient pharmacy orderable item (#101.43, ID ending 99PSP) and a dispense drug (#50) of it, for the medication
# dialog's checks.
pharmacy_items = run.call("DdrFileman.lister(ORDERABLE ITEMS)") do
  RpmsRpc::DdrFileman.lister(file: "101.43", fields: "2", flags: "IP", max: "1", screen: "I $P($G(^ORD(101.43,Y,0)),U,2)[\"99PSP\"")
end
pharmacy_item = Array(pharmacy_items && pharmacy_items[:entries]).first
ctx[:orderable] = pharmacy_item && pharmacy_item[:ien]
pharmacy_oi = pharmacy_item && pharmacy_item[:pieces].first.to_i
if pharmacy_oi.to_i.positive?
  drugs = run.call("DdrFileman.lister(DRUG)") do
    RpmsRpc::DdrFileman.lister(file: "50", fields: ".01", flags: "IP", max: "1", screen: "I +$G(^PSDRUG(Y,2))=#{pharmacy_oi}")
  end
  ctx[:drug] = first_ien(drugs && drugs[:entries], :ien)
end
# The outpatient medication dialog (#101.41), for the read that asks whether a dialog is an IV quick order.
ctx[:dialog] = run.call("Order.dialog_ien") { RpmsRpc::Order.dialog_ien("PSO OERR") }
# An education topic (#9999999.09), for the read that asks whether a PCE item maps to a CPT.
topics = run.call("DdrFileman.lister(EDUCATION TOPICS)") { RpmsRpc::DdrFileman.lister(file: "9999999.09", fields: ".01", max: "1") }
ctx[:education_topic] = first_ien(topics && topics[:entries], :ien)
# An exam type (#9999999.15), for the read that lists the results an exam allows.
exams = run.call("DdrFileman.lister(EXAM)") { RpmsRpc::DdrFileman.lister(file: "9999999.15", fields: ".01", max: "1") }
ctx[:exam] = first_ien(exams && exams[:entries], :ien)
roots = run.call("NoteTemplate.roots") { RpmsRpc::NoteTemplate.roots(duz) }
ctx[:template] = first_ien(roots, :ien, :id)
hlocs = run.call("Scheduling.hospital_locations") { RpmsRpc::Scheduling.hospital_locations }
ctx[:location] = first_ien(hlocs, :ien, :id, :location_ien)
# The cover-sheet reminders, unevaluated, give the reminder-scoped reads their reminder.
reminders = run.call("Reminders.unevaluated") { RpmsRpc::Reminders.unevaluated(ctx[:dfn], ctx[:location]) }
ctx[:reminder] = Array(reminders).first&.to_s
puts "resolved: #{ctx.reject { |k, _| k == :duz }.map { |k, v| "#{k}=#{v || '-'}" }.join(' ')}"

d = ctx[:dfn]
cases = {
  # identity / session
  "Authentication.user_info" => -> { RpmsRpc::Authentication.user_info(duz) },
  "Session.bootstrap" => -> { RpmsRpc::Session.bootstrap(duz) },
  "Site.current" => -> { RpmsRpc::Site.current(duz) },
  "Site.list" => -> { RpmsRpc::Site.list(duz) },
  "UserManagement.search(\"PROV\")" => -> { RpmsRpc::UserManagement.search("PROV") },
  "UserManagement.find" => -> { RpmsRpc::UserManagement.find(duz) },
  "Practitioner.search(\"PROV\")" => -> { RpmsRpc::Practitioner.search("PROV") },
  "Practitioner.find" => -> { RpmsRpc::Practitioner.find(duz) },
"Order.expired_search_start" => -> { RpmsRpc::Order.expired_search_start },
"Orwu.dialog_datetime(\"T\")" => -> { RpmsRpc::Orwu.dialog_datetime("T") },
"Orwu.valid_datetime(\"T-7\")" => -> { RpmsRpc::Orwu.valid_datetime("T-7") },
"Orwu.external_name" => -> { RpmsRpc::Orwu.external_name(duz, "200") },
"Encounter.anytime_encounters?" => -> { RpmsRpc::Encounter.anytime_encounters? },
"ESignature.pki_user?" => -> { RpmsRpc::ESignature.pki_user? },
"ESignature.pki_site?" => -> { RpmsRpc::ESignature.pki_site? },
"Order.pfss_active?" => -> { RpmsRpc::Order.pfss_active? },
  "Authentication.has_security_key?(\"PROVIDER\")" => -> { RpmsRpc::Authentication.has_security_key?(duz, "PROVIDER") },
  "Agg.available?" => -> { RpmsRpc::Agg.available? },
  "PatientSelection.find(\"X\")" => -> { RpmsRpc::PatientSelection.find("X") },
  # patient chart
  "Patient.find" => -> { RpmsRpc::Patient.find(d) },
  "Patient.brief_header" => -> { RpmsRpc::Patient.brief_header(d) },
  "Allergy.for_patient" => -> { RpmsRpc::Allergy.for_patient(d) },
  "Allergy.assessment" => -> { RpmsRpc::Allergy.assessment(d) },
  "Vital.for_patient" => -> { RpmsRpc::Vital.for_patient(d) },
  "Medication.for_patient" => -> { RpmsRpc::Medication.for_patient(d) },
  # the Cover Sheet's VueCentric-only reads (ADR 0011)
  "Vital.latest_by_type" => -> { RpmsRpc::Vital.latest_by_type(d) },
  "Vital.grid" => -> { RpmsRpc::Vital.grid(d) },
  "Vital.validate" => -> { RpmsRpc::Vital.validate(d, [ { abbreviation: "TMP", value: 98.6 } ]) },
  "Medication.profile" => -> { RpmsRpc::Medication.profile(d) },
  "Lab.cover_sheet_orders" => -> { RpmsRpc::Lab.cover_sheet_orders(d) },
  "Patient.postings" => -> { RpmsRpc::Patient.postings(d) },
  "Allergy.awaiting_signature" => -> { RpmsRpc::Allergy.awaiting_signature(d) },
  "PatientGoal.for_patient" => -> { RpmsRpc::PatientGoal.for_patient(d) },
  # the encounter components' PCC V-file reads (ADR 0011)
  "Pov.for_patient" => -> { RpmsRpc::Pov.for_patient(d) },
  "ExamComponent.for_patient" => -> { RpmsRpc::ExamComponent.for_patient(d) },
  "PatientEducation.for_patient" => -> { RpmsRpc::PatientEducation.for_patient(d) },
  "HealthFactor.for_patient" => -> { RpmsRpc::HealthFactor.for_patient(d) },
  "Procedure.for_patient" => -> { RpmsRpc::Procedure.for_patient(d) },
  "Immunization.text_summary" => -> { RpmsRpc::Immunization.text_summary(d) },
  "Image.exams_for_patient" => -> { RpmsRpc::Image.exams_for_patient(d) },
  "Referral.for_patient" => -> { RpmsRpc::Referral.for_patient(d) },
  "Tribal.enrollment" => -> { RpmsRpc::Tribal.enrollment(d) },
  "Tribal.eligibility" => -> { RpmsRpc::Tribal.eligibility(d) },
  "Adt.admissions" => -> { RpmsRpc::Adt.admissions(d) },
  "Adt.current_location" => -> { RpmsRpc::Adt.current_location(d) },
  "Phr.enrollment_status" => -> { RpmsRpc::Phr.enrollment_status(d) },
  "Phr.counts" => -> { RpmsRpc::Phr.counts(d) },
  "Order.sheets_for_patient" => -> { RpmsRpc::Order.sheets_for_patient(d) },
  "Order.unsigned_for_patient" => -> { RpmsRpc::Order.unsigned_for_patient(d) },
  # the Orders tab's VueCentric-only reads (ADR 0011)
  "Order.delayed_events" => -> { RpmsRpc::Order.delayed_events(d) },
  "Order.clinical_indications" => -> { RpmsRpc::Order.clinical_indications(d) },
  "Problem.provider_list" => -> { RpmsRpc::Problem.provider_list(d) },
  "Problem.coded_active" => -> { RpmsRpc::Problem.coded_active(d) },
  "Reminders.categories" => -> { RpmsRpc::Reminders.categories(d, ctx[:location]) },
  "HealthSummary.for_patient" => -> { RpmsRpc::HealthSummary.for_patient(d) },
  "HealthSummary.clinical_reminders" => -> { RpmsRpc::HealthSummary.clinical_reminders(d) },
  "BehavioralHealth.visits" => -> { RpmsRpc::BehavioralHealth.visits(d, from: year_ago, to: today) },
  "BehavioralHealth.treatment_plans" => -> { RpmsRpc::BehavioralHealth.treatment_plans(d, from: year_ago, to: today) },
  "BehavioralHealth.suicide_forms" => -> { RpmsRpc::BehavioralHealth.suicide_forms(d, from: year_ago, to: today) },
  # reference data
  "Symptom.defaults" => -> { RpmsRpc::Symptom.defaults },
  "Symptom.search(\"COUGH\")" => -> { RpmsRpc::Symptom.search("COUGH") },
  "Allergen.search(\"PENIC\")" => -> { RpmsRpc::Allergen.search("PENIC") },
  "Problem.lex_search(\"DIABETES\")" => -> { RpmsRpc::Problem.lex_search("DIABETES") },
  "ImmunizationRefusal.reasons" => -> { RpmsRpc::ImmunizationRefusal.reasons },
  "Tribal.tribes" => -> { RpmsRpc::Tribal.tribes },
  "Order.all_sheets" => -> { RpmsRpc::Order.all_sheets },
  "Scheduling.clinic_setup" => -> { RpmsRpc::Scheduling.clinic_setup },
  "Scheduling.all_appointments(30d)" => -> { RpmsRpc::Scheduling.all_appointments(start_date: today - 30, end_date: today + 30) },
  "Referral.purposes" => -> { RpmsRpc::Referral.purposes },
  "Referral.health_summary_types" => -> { RpmsRpc::Referral.health_summary_types }
}
# Vital.template takes the patient and a visit string (#259); Encounter.visit_string builds that string locally and
# sends no RPC, so it is an argument here, not a case (#795).
cases["Vital.template"] = -> { RpmsRpc::Vital.template(d, RpmsRpc::Encounter.visit_string(ctx[:location], today, "A")) } if ctx[:location]
cases["Reminders.applicable"] = -> { RpmsRpc::Reminders.applicable(d, ctx[:location]) } # location optional: sent empty when unknown (#238)
cases["DgPatientSelect.means_test_message"] = -> { RpmsRpc::DgPatientSelect.means_test_message(d) }
cases["Patient.remote_facilities"] = -> { RpmsRpc::Patient.remote_facilities(d) }
if ctx[:location]
  cases["Location.imo_authorized?"] = -> { RpmsRpc::Location.imo_authorized?(d, ctx[:location]) }
  cases["Encounter.visit_types"] = -> { RpmsRpc::Encounter.visit_types(ctx[:location]) }
end
if ctx[:title] && ctx[:location]
  cases["ProgressNote.one_visit_note_exists?"] = lambda {
    RpmsRpc::ProgressNote.one_visit_note_exists?(d, ctx[:title], RpmsRpc::Encounter.visit_string(ctx[:location], today, "A"))
  }
end
cases["ProgressNote.saved_state"] = -> { RpmsRpc::ProgressNote.saved_state(ctx[:note_dfn], ctx[:note]) } if ctx[:note]
cases["BehavioralHealth.visit_information"] = -> { RpmsRpc::BehavioralHealth.visit_information(ctx[:visit_dfn], ctx[:visit]) } if ctx[:visit]
cases["Pov.for_visit"] = -> { RpmsRpc::Pov.for_visit(ctx[:visit_dfn], ctx[:visit]) } if ctx[:visit]
cases["ChiefComplaint.for_visit"] = -> { RpmsRpc::ChiefComplaint.for_visit(ctx[:visit_dfn], ctx[:visit]) } if ctx[:visit]
cases["PatientEducation.problem_linked"] = -> { RpmsRpc::PatientEducation.problem_linked(ctx[:visit_dfn], ctx[:visit]) } if ctx[:visit]
cases["Encounter.activity_time"] = -> { RpmsRpc::Encounter.activity_time(ctx[:visit_dfn], ctx[:visit], duz) } if ctx[:visit]
cases["Encounter.providers"] = -> { RpmsRpc::Encounter.providers(d, ctx[:own_visit]) } if ctx[:own_visit]
cases["Notifications.message"] = -> { RpmsRpc::Notifications.message(ctx[:alert]) } if ctx[:alert]
cases["ProgressNote.fetch_text"] = -> { RpmsRpc::ProgressNote.fetch_text(ctx[:note_dfn], ctx[:note]) } if ctx[:note]
# what VueCentric asks before it edits or signs a note, and the PCE reads that find the note's visit
cases["ProgressNote.authorize"] = -> { RpmsRpc::ProgressNote.authorize(ctx[:note_dfn], ctx[:note]) } if ctx[:note]
cases["ESignature.which_action"] = -> { RpmsRpc::ESignature.which_action(ctx[:note_dfn], ctx[:note], duz) } if ctx[:note]
cases["ClinicalEvent.visit_for_note"] = -> { RpmsRpc::ClinicalEvent.visit_for_note(ctx[:note], ctx[:note_dfn]) } if ctx[:note]
cases["ClinicalEvent.visit_status"] = -> { RpmsRpc::ClinicalEvent.visit_status(ctx[:note], ctx[:note_dfn]) } if ctx[:note]
cases["ClinicalEvent.note_visit_string"] = -> { RpmsRpc::ClinicalEvent.note_visit_string(ctx[:note], ctx[:note_dfn]) } if ctx[:note]
cases["ProgressNote.title_print_name"] = -> { RpmsRpc::ProgressNote.title_print_name(ctx[:title]) } if ctx[:title]
cases["ProgressNote.consult_title?"] = -> { RpmsRpc::ProgressNote.consult_title?(ctx[:title]) } if ctx[:title]
cases["ProgressNote.record_flag_title?"] = -> { RpmsRpc::ProgressNote.record_flag_title?(ctx[:title]) } if ctx[:title]
cases["ProgressNote.requires_cosignature?"] = -> { RpmsRpc::ProgressNote.requires_cosignature?(ctx[:title]) } if ctx[:title]
cases["ProgressNote.has_text?"] = -> { RpmsRpc::ProgressNote.has_text?(ctx[:note_dfn], ctx[:note]) } if ctx[:note]
cases["ProgressNote.request_reference"] = -> { RpmsRpc::ProgressNote.request_reference(ctx[:note_dfn], ctx[:note]) } if ctx[:note]
cases["ProgressNote.interdisciplinary_attachable"] = -> { RpmsRpc::ProgressNote.interdisciplinary_attachable(ctx[:note_dfn], ctx[:note]) } if ctx[:note]
cases["ProgressNote.interdisciplinary_receivable"] = -> { RpmsRpc::ProgressNote.interdisciplinary_receivable(ctx[:note_dfn], ctx[:note]) } if ctx[:note]
cases["ProgressNote.titles"] = -> { RpmsRpc::ProgressNote.titles }
cases["Medication.valid_schedule?(\"Q2H\")"] = -> { RpmsRpc::Medication.valid_schedule?("Q2H") }
cases["Medication.valid_quantity?(90)"] = -> { RpmsRpc::Medication.valid_quantity?(90) }
cases["Medication.prescriber_authorization"] = -> { RpmsRpc::Medication.prescriber_authorization(duz) }
cases["RefillRequest.queue"] = -> { RpmsRpc::RefillRequest.queue }
cases["RefillRequest.queue_count"] = -> { RpmsRpc::RefillRequest.queue_count(d) }
cases["Medication.schedules"] = -> { RpmsRpc::Medication.schedules(d) }
cases["Order.iv_quick_order?"] = -> { RpmsRpc::Order.iv_quick_order?(ctx[:dialog]) } if ctx[:dialog]
cases["Encounter.cpt_mappings"] = -> { RpmsRpc::Encounter.cpt_mappings([ "#{ctx[:education_topic]};AUTTEDT(" ]) } if ctx[:education_topic]
cases["Encounter.field_codes"] = -> { RpmsRpc::Encounter.field_codes("9000010.16", ".06") }
if ctx[:orderable] && ctx[:drug]
  q2h = [ { units: "1", schedule: "Q2H" } ]
  cases["Medication.default_days_supply"] = -> { RpmsRpc::Medication.default_days_supply(d, drug_ien: ctx[:drug], orderable_ien: ctx[:orderable], doses: q2h) }
  cases["Medication.quantity_for_days"] = -> { RpmsRpc::Medication.quantity_for_days(d, drug_ien: ctx[:drug], days_supply: 30, doses: q2h) }
end
cases["Order.controlled_substance?"] = -> { RpmsRpc::Order.controlled_substance?(ctx[:any_order_dfn], ctx[:any_order]) } if ctx[:any_order]
cases["Order.dea_text"] = -> { RpmsRpc::Order.dea_text }
cases["Order.dea_signing_info"] = -> { RpmsRpc::Order.dea_signing_info(d) }
if ctx[:any_order]
  cases["Order.find"] = -> { RpmsRpc::Order.find(ctx[:any_order_dfn], ctx[:any_order]) }
  cases["Order.patient_event_ien"] = -> { RpmsRpc::Order.patient_event_ien(ctx[:any_order_dfn], ctx[:any_order]) }
end
cases["Order.event"] = -> { RpmsRpc::Order.event(ctx[:any_order_dfn], ctx[:patient_event]) } if ctx[:patient_event]
if ctx[:any_order]
  cases["Order.action_validity"] = -> { RpmsRpc::Order.action_validity(ctx[:any_order_dfn], ctx[:any_order], :discontinue) }
  cases["Order.signature_required?"] = -> { RpmsRpc::Order.signature_required?(ctx[:any_order_dfn], ctx[:any_order]) }
  cases["Order.session_checks"] = -> { RpmsRpc::Order.session_checks(ctx[:any_order_dfn], [ ctx[:any_order] ]) }
end
if ctx[:any_order] && ctx[:location]
  cases["Order.copies_to_print"] = -> { RpmsRpc::Order.copies_to_print(ctx[:any_order_dfn], ctx[:location], { ctx[:any_order].to_s => :released }) }
end
cases["Order.display_checks"] = -> { RpmsRpc::Order.display_checks(d, "PSO") }
cases["Order.requesting_physician_cancelled_reason_ien"] = -> { RpmsRpc::Order.requesting_physician_cancelled_reason_ien }
cases["Medication.drug_message"] = -> { RpmsRpc::Medication.drug_message(ctx[:drug]) } if ctx[:drug]
cases["ExamComponent.entry_types"] = -> { RpmsRpc::ExamComponent.entry_types }
cases["ExamComponent.results"] = -> { RpmsRpc::ExamComponent.results(ctx[:exam]) } if ctx[:exam]
cases["HealthFactor.entry_types"] = -> { RpmsRpc::HealthFactor.entry_types }
cases["PatientEducation.topic_category"] = -> { RpmsRpc::PatientEducation.topic_category(ctx[:education_topic]) } if ctx[:education_topic]
cases["PatientEducation.problem_subtopics"] = -> { RpmsRpc::PatientEducation.problem_subtopics }
cases["ProgressNote.personal_titles"] = -> { RpmsRpc::ProgressNote.personal_titles }
cases["ProgressNote.document_parameters"] = -> { RpmsRpc::ProgressNote.document_parameters(ctx[:title] || RpmsRpc::ProgressNote::PROGRESS_NOTES_CLASS) }
cases["Medication.dea_check_fails?"] = -> { RpmsRpc::Medication.dea_check_fails?(ctx[:orderable], duz) } if ctx[:orderable]
cases["Order.orderable_inactive_message"] = -> { RpmsRpc::Order.orderable_inactive_message(ctx[:orderable]) } if ctx[:orderable]
if ctx[:orderable] && ctx[:drug]
  cases["Medication.max_refills"] = lambda {
    RpmsRpc::Medication.max_refills(d, drug_ien: ctx[:drug], days_supply: 90, orderable_ien: ctx[:orderable])
  }
end
# The result reads answer only for an order on its patient's list, so they take the first order on file and its patient
# when the discovered patient has none.
cases["Order.result"] = -> { RpmsRpc::Order.result(ctx[:any_order_dfn], ctx[:any_order]) } if ctx[:any_order]
cases["Order.result_history"] = -> { RpmsRpc::Order.result_history(ctx[:any_order_dfn], ctx[:any_order]) } if ctx[:any_order]
cases["Order.summaries"] = -> { RpmsRpc::Order.summaries(ctx[:any_order_dfn], [ ctx[:any_order] ]) } if ctx[:any_order]
cases["Consult.find"] = -> { RpmsRpc::Consult.find(ctx[:consult_dfn], ctx[:consult]) } if ctx[:consult]
cases["Consult.resubmittable"] = -> { RpmsRpc::Consult.resubmittable(ctx[:consult_dfn], ctx[:consult]) } if ctx[:consult]
cases["Consult.fetch_text"] = -> { RpmsRpc::Consult.fetch_text(ctx[:consult_dfn], ctx[:consult]) } if ctx[:consult]
cases["Consult.unresolved"] = -> { RpmsRpc::Consult.unresolved(d) }
if ctx[:consult_service]
  cases["Consult.provisional_diagnosis_prompt"] = -> { RpmsRpc::Consult.provisional_diagnosis_prompt(ctx[:consult_service]) }
  cases["Consult.prerequisites"] = -> { RpmsRpc::Consult.prerequisites(d, ctx[:consult_service]) }
end
cases["Lab.specimen"] = -> { RpmsRpc::Lab.specimen(ctx[:lab_dfn]) } if ctx[:lab_dfn]
cases["Problem.details"] = -> { RpmsRpc::Problem.details(d, ctx[:problem]) } if ctx[:problem]
cases["Problem.audit_history"] = -> { RpmsRpc::Problem.audit_history(d, ctx[:problem]) } if ctx[:problem]
cases["Problem.integrated_entry"] = -> { RpmsRpc::Problem.integrated_entry(d, ctx[:problem]) } if ctx[:problem]
cases["Problem.duplicate_check"] = -> { RpmsRpc::Problem.duplicate_check(d, ctx[:snomed]) } if ctx[:snomed]
# The problem edit load (#957) takes the same problem, the signed-on provider, and the facility the problem is numbered
# under (LOCATION .06, an INSTITUTION), where GETFLDS^GMPLEDT3 looks for the provider's notes.
if ctx[:problem]
  numbered_at = run.call("DdrFileman.gets_entry(PROBLEM, the discovered patient's first)") do
    RpmsRpc::DdrFileman.gets_entry(file: "9000011", iens: "#{ctx[:problem]},", fields: ".06", flags: "I")
  end
  institution = numbered_at&.dig(:fields, ".06", :internal).to_s
  if institution.match?(/\A[1-9]\d*\z/)
    cases["Problem.edit_load"] = -> { RpmsRpc::Problem.edit_load(d, ctx[:problem], provider_duz: duz, institution_ien: institution) }
  end
end
cases["Reminders.education_topics"] = -> { RpmsRpc::Reminders.education_topics(ctx[:reminder]) } if ctx[:reminder]
cases["Reminders.web_references"] = -> { RpmsRpc::Reminders.web_references(ctx[:reminder]) } if ctx[:reminder]
cases["NoteTemplate.items"] = -> { RpmsRpc::NoteTemplate.items(ctx[:template]) } if ctx[:template]
cases["NoteTemplate.boilerplate"] = -> { RpmsRpc::NoteTemplate.boilerplate(ctx[:template]) } if ctx[:template]
cases["NoteTemplate.access_level"] = -> { RpmsRpc::NoteTemplate.access_level(ctx[:template], duz) } if ctx[:template]
cases["NoteTemplate.text"] = -> { RpmsRpc::NoteTemplate.text([ "|PATIENT NAME|" ], dfn: ctx[:dfn]) }
# Wrapped reads with a live spec and no catalogue case before (#957): the provider's PCC, immunization, problem, order
# and note reads, on the fixtures resolved above.
cases["Encounter.open"] = -> { RpmsRpc::Encounter.open(d, ctx[:own_visit]) } if ctx[:own_visit]
cases["PatientSelection.find(DFN)"] = -> { RpmsRpc::PatientSelection.find(d) }
cases["Measurement.for_visit"] = -> { RpmsRpc::Measurement.for_visit(ctx[:visit_dfn], ctx[:visit]) } if ctx[:visit]
cases["Measurement.latest"] = -> { RpmsRpc::Measurement.latest(d) }
cases["Authentication.component_security"] = lambda {
  RpmsRpc::Authentication.component_security(keys: [ "PROVIDER" ], parameters: [ "BGO DISABLE PROB LIST EDITING" ])
}
cases["Authentication.option_access"] = -> { RpmsRpc::Authentication.option_access([ "CIAV VUECENTRIC" ]) }
cases["Practitioner.roles"] = -> { RpmsRpc::Practitioner.roles(duz) }
cases["Immunization.contraindications"] = -> { RpmsRpc::Immunization.contraindications }
cases["Immunization.state_forecaster_on?"] = -> { RpmsRpc::Immunization.state_forecaster_on? }
cases["Eligibility.for_patient"] = -> { RpmsRpc::Eligibility.for_patient(d) }
cases["Referral.providers"] = -> { RpmsRpc::Referral.providers }
cases["Problem.init_patient"] = -> { RpmsRpc::Problem.init_patient(d) }
cases["Problem.clinic_search"] = -> { RpmsRpc::Problem.clinic_search(ctx[:location]) } if ctx[:location]
cases["HealthSummary.reminder_detail"] = -> { RpmsRpc::HealthSummary.reminder_detail(d, ctx[:reminder]) } if ctx[:reminder]
cases["Order.checking_enabled?"] = -> { RpmsRpc::Order.checking_enabled? }
cases["Order.display_group_ien(\"ALL SERVICES\")"] = -> { RpmsRpc::Order.display_group_ien("ALL SERVICES") }
cases["ClinicalEvent.education_topics"] = -> { RpmsRpc::ClinicalEvent.education_topics }
cases["ClinicalEvent.exam_types"] = -> { RpmsRpc::ClinicalEvent.exam_types }
cases["ClinicalEvent.health_factor_types"] = -> { RpmsRpc::ClinicalEvent.health_factor_types }
cases["ClinicalEvent.immunization_types"] = -> { RpmsRpc::ClinicalEvent.immunization_types }
cases["ClinicalEvent.skin_test_types"] = -> { RpmsRpc::ClinicalEvent.skin_test_types }
cases["ClinicalEvent.pce_for_note"] = -> { RpmsRpc::ClinicalEvent.pce_for_note(ctx[:note], ctx[:note_dfn]) } if ctx[:note]
# The provider's last wrapped reads with a live spec and no catalogue case (#957): the chart's orders, medications and
# flags, patient selection, terminology and referred care. Each patient-keyed read takes a patient the demo data gives it:
# the first ACTIVE PRF ASSIGNMENT's (#26.13 .01, STATUS .03) for the record flags, the first V IMMUNIZATION's (.02) for the
# immunizations, the first PRESCRIPTION's (#52, PATIENT 2) for the active medications and one prescription's detail, and
# the patient of the first discharge movement (#405, TRANSACTION .02 = 3) for the discharge of the admission it closes
# (.14). The discovered patient's date of birth (.03) and SSN (.09) drive the identifier look-ups. Left out, each answering
# empty on the demo data: the problem comments (no problem note on file), the order action text (none for any demo
# order), the date of death and primary care (no deceased patient, no team), the referrals on a visit (no V REFERRAL),
# the clinical reviews on a visit (none filed), the immunization registry case and state forecast run, the saved
# terminology preferences, and the refill request reads (no refill request on file).
flag_on_file = run.call("DdrFileman.lister(PRF ASSIGNMENT, active)") do
  RpmsRpc::DdrFileman.lister(file: "26.13", fields: ".01", flags: "IP", max: "1", screen: "I $P($G(^DGPF(26.13,Y,0)),U,3)=1")
end
flag_dfn = Array(flag_on_file && flag_on_file[:entries]).map { |e| e[:pieces].first.to_s }.find { |dfn| dfn.match?(/\A[1-9]\d*\z/) }
cases["Patient.flags(an active flag's patient)"] = -> { RpmsRpc::Patient.flags(flag_dfn) } if flag_dfn
imm_on_file = run.call("DdrFileman.lister(V IMMUNIZATION)") { RpmsRpc::DdrFileman.lister(file: "9000010.11", fields: ".02", flags: "IP", max: "1") }
imm_dfn = Array(imm_on_file && imm_on_file[:entries]).map { |e| e[:pieces].first.to_s }.find { |dfn| dfn.match?(/\A[1-9]\d*\z/) }
cases["Immunization.for_patient(V IMMUNIZATION's patient)"] = -> { RpmsRpc::Immunization.for_patient(imm_dfn) } if imm_dfn
rx_on_file = run.call("DdrFileman.lister(PRESCRIPTION)") { RpmsRpc::DdrFileman.lister(file: "52", fields: "2", flags: "IP", max: "1") }
rx_dfn = Array(rx_on_file && rx_on_file[:entries]).map { |e| e[:pieces].first.to_s }.find { |dfn| dfn.match?(/\A[1-9]\d*\z/) }
if rx_dfn
  rx_id = Array(run.call("Medication.for_patient(PRESCRIPTION's patient)") { RpmsRpc::Medication.for_patient(rx_dfn) }).first&.dig(:id)
  cases["Medication.active_for_patient(PRESCRIPTION's patient)"] = -> { RpmsRpc::Medication.active_for_patient(rx_dfn) }
  cases["Medication.find(PRESCRIPTION's patient)"] = -> { RpmsRpc::Medication.find(rx_dfn, rx_id) } if rx_id
end
discharge_on_file = run.call("DdrFileman.lister(PATIENT MOVEMENT, discharge)") do
  RpmsRpc::DdrFileman.lister(file: "405", fields: ".03;.14", flags: "IP", max: "1", screen: "I $P($G(^DGPM(Y,0)),U,2)=3")
end
discharge = Array(discharge_on_file && discharge_on_file[:entries]).first
if discharge && discharge[:pieces].all? { |p| p.to_s.match?(/\A[1-9]\d*\z/) }
  adt_dfn, admission_ien = discharge[:pieces]
  admission = Array(run.call("Adt.admissions(discharged patient)") { RpmsRpc::Adt.admissions(adt_dfn) }).find { |a| a[:movement_ien].to_s == admission_ien }
  cases["Adt.discharge_datetime(a discharged admission)"] = -> { RpmsRpc::Adt.discharge_datetime(adt_dfn, admission[:movement_datetime]) } if admission
end
ids_on_file = run.call("DdrFileman.gets_entry(PATIENT, the discovered patient)") do
  RpmsRpc::DdrFileman.gets_entry(file: "2", iens: "#{d},", fields: ".03;.09", flags: "I")
end
dob, ssn = %w[.03 .09].map { |f| ids_on_file&.dig(:fields, f, :internal).to_s }
if dob.match?(/\A\d{7}\z/)
  typed_dob = "#{dob[3, 2].to_i}/#{dob[5, 2].to_i}/#{dob[0, 3].to_i + 1700}"
  cases["PatientSelection.find(date of birth)"] = -> { RpmsRpc::PatientSelection.find(typed_dob) }
end
if ssn.match?(/\A\d{9}\z/)
  cases["PatientSelection.find(SSN)"] = -> { RpmsRpc::PatientSelection.find("#{ssn[0, 3]}-#{ssn[3, 2]}-#{ssn[5, 4]}") }
  cases["Patient.find_by_ssn"] = -> { RpmsRpc::Patient.find_by_ssn(ssn) }
end
# ADT's patient-selection reads (DGWPT), which every role's CIAV VUECENTRIC allows.
cases["DgPatientSelect.clinic_date_ranges"] = -> { RpmsRpc::DgPatientSelect.clinic_date_ranges }
cases["DgPatientSelect.last_selected"] = -> { RpmsRpc::DgPatientSelect.last_selected }
cases["DgPatientSelect.sensitivity"] = -> { RpmsRpc::DgPatientSelect.sensitivity(d) }
cases["DgPatientSelect.means_test_required?"] = -> { RpmsRpc::DgPatientSelect.means_test_required?(d) }
# FileMan's validators, which file nothing: a second entry named like the first TIU TEMPLATE FIELD (#8927.1, a keyed file)
# breaks its key, and an enrollment number is checked against PATIENT's (#9000001) input transform.
key_on_file = run.call("DdrFileman.lister(TIU TEMPLATE FIELD)") { RpmsRpc::DdrFileman.lister(file: "8927.1", fields: "@;.01", flags: "IP", max: "1") }
key_name = Array(key_on_file && key_on_file[:entries]).first&.dig(:pieces)&.first
if key_name
  cases["DdrFileman.validate_key(a duplicate TIU TEMPLATE FIELD)"] = lambda {
    RpmsRpc::DdrFileman.validate_key(values: [ { file: "8927.1", iens: "+1,", field: ".01", value: key_name } ])
  }
end
cases["Tribal.validate(\"SYN12345\")"] = -> { RpmsRpc::Tribal.validate("SYN12345") }
# The Cover Sheet's and the chart context's VueCentric-only reads (#957, ADR 0011). Each patient-keyed read takes a patient
# the demo data gives it: the first PATIENT ALLERGIES (#120.8 .01) entry's for the allergies, the
# first PROBLEM's (#9000011 .02) for the problems, the first PRESCRIPTION's for the medications, the first VISIT's and that
# visit for the visit list and its data entry load, and the first PATIENT (#2) with a STREET ADDRESS [LINE 1] (.111) for
# the address. The stop code is the first clinic's own (#44 8, then #40.7 1).
allergy_on_file = run.call("DdrFileman.lister(PATIENT ALLERGIES)") { RpmsRpc::DdrFileman.lister(file: "120.8", fields: ".01", flags: "IP", max: "1") }
allergy_dfn = Array(allergy_on_file && allergy_on_file[:entries]).map { |e| e[:pieces].first.to_s }.find { |dfn| dfn.match?(/\A[1-9]\d*\z/) }
if allergy_dfn
  cases["Allergy.cover_sheet(an allergy's patient)"] = -> { RpmsRpc::Allergy.cover_sheet(allergy_dfn) }
end
problem_on_file = run.call("DdrFileman.lister(PROBLEM)") { RpmsRpc::DdrFileman.lister(file: "9000011", fields: ".02", flags: "IP", max: "1") }
problem_dfn = Array(problem_on_file && problem_on_file[:entries]).map { |e| e[:pieces].first.to_s }.find { |dfn| dfn.match?(/\A[1-9]\d*\z/) }
cases["Problem.cover_sheet(a problem's patient)"] = -> { RpmsRpc::Problem.cover_sheet(problem_dfn) } if problem_dfn
cases["Medication.cover_sheet(PRESCRIPTION's patient)"] = -> { RpmsRpc::Medication.cover_sheet(rx_dfn) } if rx_dfn
if ctx[:visit]
  cases["Encounter.cover_sheet(VISIT's patient)"] = -> { RpmsRpc::Encounter.cover_sheet(ctx[:visit_dfn]) }
  cases["Encounter.data_entry(the first VISIT)"] = -> { RpmsRpc::Encounter.data_entry(ctx[:visit_dfn], ctx[:visit]) }
end
cases["Reminders.cover_sheet"] = -> { RpmsRpc::Reminders.cover_sheet(d, ctx[:location]) }
address_on_file = run.call("DdrFileman.lister(PATIENT, with an address)") do
  RpmsRpc::DdrFileman.lister(file: "2", fields: ".111", flags: "IP", max: "1", screen: "I $P($G(^DPT(Y,.11)),U)]\"\"")
end
address_dfn = Array(address_on_file && address_on_file[:entries]).first&.dig(:ien).to_s
cases["Patient.address_and_phones(a patient with an address)"] = -> { RpmsRpc::Patient.address_and_phones(address_dfn) } if address_dfn.match?(/\A[1-9]\d*\z/)
cases["Authentication.user_context"] = -> { RpmsRpc::Authentication.user_context }
cases["Authentication.keys_held(\"PROVIDER\", \"ORES\")"] = -> { RpmsRpc::Authentication.keys_held(%w[PROVIDER ORES]) }
cases["Practitioner.names_from(\"\", key: \"PROVIDER\")"] = -> { RpmsRpc::Practitioner.names_from("", key: "PROVIDER", max: 10) }
clinic = Array(run.call("Location.clinics") { RpmsRpc::Location.clinics("", max: 10) }).first
if clinic
  stop = run.call("DdrFileman.gets_entry(HOSPITAL LOCATION, the first clinic's stop code)") do
    RpmsRpc::DdrFileman.gets_entry(file: "44", iens: "#{clinic[:ien]},", fields: "8", flags: "I")
  end&.dig(:fields, "8", :internal).to_s
  amis = stop.match?(/\A[1-9]\d*\z/) && run.call("DdrFileman.gets_entry(CLINIC STOP)") do
    RpmsRpc::DdrFileman.gets_entry(file: "40.7", iens: "#{stop},", fields: "1", flags: "I")
  end&.dig(:fields, "1", :internal).to_s
  cases["Location.stop_code?(the first clinic's)"] = -> { RpmsRpc::Location.stop_code?(clinic[:ien], amis) } if amis.to_s.match?(/\A[0-9A-Z]{1,3}\z/)
end
cases["ExamComponent.result_codes"] = -> { RpmsRpc::ExamComponent.result_codes(ctx[:exam]) } if ctx[:exam]
# The PCC data entry components' checks and lists (#957, ADR 0011). The problem number takes a problem's patient (above).
# The asthma, map advice, qualifier, fracture and injury reads take the first term of the asthma subset (BGOSNLK SUBSET),
# and the injury check the first VISIT and its patient. The E&M reads take the service type that visit's clinic stop
# selects, and its first level that holds codes, for the visit's patient.
cases["ChiefComplaint.pick_list(:symptom)"] = -> { RpmsRpc::ChiefComplaint.pick_list(:symptom) }
cases["Problem.next_id(a problem's patient)"] = -> { RpmsRpc::Problem.next_id(problem_dfn) } if problem_dfn
asthma = Array(run.call("Problem.subset_terms(\"EHR IPL ASTHMA DXS\")") { RpmsRpc::Problem.subset_terms("EHR IPL ASTHMA DXS") }).first
if asthma
  cases["Problem.asthma_code?(an asthma term)"] = -> { RpmsRpc::Problem.asthma_code?(asthma[:icd_code], description_id: asthma[:description_id]) }
  cases["Problem.asthma_classes(an asthma term)"] = -> { RpmsRpc::Problem.asthma_classes(asthma[:icd_code], description_id: asthma[:description_id]) }
  cases["Problem.map_advice(an asthma term)"] = -> { RpmsRpc::Problem.map_advice([ asthma[:concept_id] ]) }
  cases["Pov.normal_abnormal_qualifier?(an asthma term)"] = -> { RpmsRpc::Pov.normal_abnormal_qualifier?(asthma[:description_id]) }
  cases["Pov.fracture_healing(an asthma term)"] = -> { RpmsRpc::Pov.fracture_healing(asthma[:concept_id]) }
  cases["Pov.injury?(the first VISIT, an asthma term)"] = -> { RpmsRpc::Pov.injury?(ctx[:visit_dfn], ctx[:visit], asthma[:concept_id]) } if ctx[:visit]
end
if ctx[:visit]
  visit_stop = run.call("Encounter.clinic_stop(the first VISIT)") { RpmsRpc::Encounter.clinic_stop(ctx[:visit_dfn], ctx[:visit]) }
  em_levels = run.call("Procedure.em_service_levels(that visit's clinic stop)") { RpmsRpc::Procedure.em_service_levels(clinic_stop: visit_stop) }
  em_level = Array(em_levels).find { |l| l[:codes].positive? }
  if em_level
    cases["Procedure.em_codes(its first level with codes)"] = lambda do
      RpmsRpc::Procedure.em_codes(em_level[:service_type_ien], em_level[:level_iens], dfn: ctx[:visit_dfn])
    end
  end
end
# The terminology reads run under BSTSRPC and the referred care reads under BMCRPC, which the provider holds and the
# registration roles do not, so they run only as a role that holds the option.
if ROLE.holds?(RpmsRpc::Terminology::CONTEXT)
  concept = Array(run.call("Terminology.search(\"diabetes\")") { RpmsRpc::Terminology.search("diabetes", max: 5) }).first
  cases["Terminology.concept"] = -> { RpmsRpc::Terminology.concept(concept[:dts_id]) } if concept
  cases["Terminology.code_sets"] = -> { RpmsRpc::Terminology.code_sets }
  cases["Terminology.subsets"] = -> { RpmsRpc::Terminology.subsets }
  cases["Terminology.from_icd9(\"250.00\")"] = -> { RpmsRpc::Terminology.from_icd9("250.00") }
end
if ROLE.holds?(RpmsRpc::Referral::CONTEXT)
  rcis_template = Array(run.call("Referral.rcis_templates") { RpmsRpc::Referral.rcis_templates }).first
  cases["Referral.rcis_template_detail"] = -> { RpmsRpc::Referral.rcis_template_detail(rcis_template[:ien]) } if rcis_template
  cases["Referral.search_referred_to(\"A\", \"N\")"] = -> { RpmsRpc::Referral.search_referred_to("A", "N") }
  cases["Referral.patient_eligibility_status"] = -> { RpmsRpc::Referral.patient_eligibility_status(d) }
  cases["Referral.check_year_site_param"] = -> { RpmsRpc::Referral.check_year_site_param }
end
# The Behavioral Health print displays take a patient with BH records: the first MHSS RECORD (#9002011) on file and its
# patient (.08), that record's patient's first suicide form and PCC problem. The PCC problem display is queued first of
# these (see the maintainer's note).
if ROLE.holds?(RpmsRpc::BehavioralHealth::CONTEXT)
  bh_on_file = run.call("DdrFileman.lister(MHSS RECORD)") { RpmsRpc::DdrFileman.lister(file: "9002011", fields: ".08", flags: "IP", max: "1") }
  bh_record = Array(bh_on_file && bh_on_file[:entries]).first
  if bh_record
    bh, bh_dfn = RpmsRpc::BehavioralHealth::Encounters, bh_record[:pieces].first
    bh_problem = Array(run.call("BehavioralHealth::Encounters.pcc_problems") { bh.pcc_problems(bh_dfn) }).first
    bh_forms = Array(run.call("BehavioralHealth.suicide_forms(MHSS RECORD's patient)") do
      RpmsRpc::BehavioralHealth.suicide_forms(bh_dfn, from: "2000101", to: "5001231")
    end)
    bh_form = bh_forms.first
    cases["BehavioralHealth::Encounters.pcc_problem_display"] = -> { bh.pcc_problem_display(bh_dfn, bh_problem[:ien]) } if bh_problem
    cases["BehavioralHealth::Encounters.encounter_form"] = -> { bh.encounter_form(bh_dfn, bh_record[:ien]) }
    cases["BehavioralHealth::Encounters.suicide_form_display"] = -> { bh.suicide_form_display(bh_dfn, bh_form[:ien]) } if bh_form
    cases["BehavioralHealth::Encounters.health_summary"] = -> { bh.health_summary(bh_dfn, type: "ADULT REGULAR") }
    cases["BehavioralHealth::Encounters.face_sheet"] = -> { bh.face_sheet(bh_dfn) }

    # Wrapped AMH reads with a live spec and no catalogue case before (#957), as the BH provider. The visit reads take
    # that patient's newest BH visit, and the reads it leads to: its activity type, the PCC visit it links to, and its
    # encounter location (the facility the banner reads at). The suicide form reads take the patient's first complete
    # form, and the plan reads the first treatment plan. Below, the POV read takes the first MHSS PROBLEM/POV
    # (#9002012.2) on file. The package's own codes are literals: activity code 12, the PHQ9 measurement (30 is out of
    # range, so the validation answers its help), MHSS RECORD's SOAP note field (3101) and its type of visit field (.33).
    # Left out, each answering empty on the demo data: the intake, group, case management, community activity and admin
    # record reads (none on file), the clinic list (a stub), the site parameters (blank fields for any IEN), the TIU
    # document of a seeded note (filed in the record), and the visit's axis III-V, chief complaint, SOAP and comment tabs.
    bh_range = { from: "2000101", to: "5001231" }
    bh_visit = Array(run.call("BehavioralHealth.visits(MHSS RECORD's patient)") { RpmsRpc::BehavioralHealth.visits(bh_dfn, **bh_range) }).first&.dig(:ien)
    bh_form_done = bh_forms.find { |f| f[:complete] }
    bh_plan = Array(run.call("BehavioralHealth.treatment_plans(MHSS RECORD's patient)") do
      RpmsRpc::BehavioralHealth.treatment_plans(bh_dfn, **bh_range)
    end).first
    if bh_visit
      bh_activity = run.call("BehavioralHealth.visit_activity") { RpmsRpc::BehavioralHealth.visit_activity(bh_dfn, bh_visit) }
      bh_info = run.call("BehavioralHealth.visit_information(BH visit)") { RpmsRpc::BehavioralHealth.visit_information(bh_dfn, bh_visit) }
      bh_facility = bh_info&.dig(:encounter_location, :ien)
      bh_pcc_visit = first_ien(run.call("BehavioralHealth::Encounters.pcc_visit_choices") do
        RpmsRpc::BehavioralHealth::Encounters.pcc_visit_choices(bh_dfn, bh_visit)
      end, :ien)
      cases["BehavioralHealth::Encounters.mhss_record_summary"] = -> { RpmsRpc::BehavioralHealth::Encounters.mhss_record_summary(bh_dfn, bh_visit) }
      cases["BehavioralHealth::Encounters.mhss_record_display"] = -> { RpmsRpc::BehavioralHealth::Encounters.mhss_record_display(bh_dfn, bh_visit) }
      cases["BehavioralHealth::Encounters.tiu_field"] = -> { RpmsRpc::BehavioralHealth::Encounters.tiu_field(bh_dfn, 3101, record_ien: bh_visit) }
      cases["BehavioralHealth::Encounters.pcc_visit?"] = -> { RpmsRpc::BehavioralHealth::Encounters.pcc_visit?(bh_dfn, bh_visit) }
      cases["BehavioralHealth::Encounters.signature_status"] = -> { RpmsRpc::BehavioralHealth::Encounters.signature_status(bh_dfn, bh_visit) }
      cases["BehavioralHealth.visit_axis_ii"] = -> { RpmsRpc::BehavioralHealth.visit_axis_ii(bh_dfn, bh_visit) }
      cases["BehavioralHealth.visit_screenings"] = -> { RpmsRpc::BehavioralHealth.visit_screenings(bh_dfn, bh_visit) }
      bh_activity_type = bh_activity&.dig(:activity_type, :ien)
      cases["BehavioralHealth::Reference.activity_passes_to_pcc?"] = -> { RpmsRpc::BehavioralHealth::Reference.activity_passes_to_pcc?(bh_activity_type) } if bh_activity_type
      if bh_facility
        cases["BehavioralHealth::Encounters.demographics"] = -> { RpmsRpc::BehavioralHealth::Encounters.demographics(bh_dfn, facility: bh_facility) }
        cases["BehavioralHealth::Encounters.next_pcc_problem_number"] = lambda {
          RpmsRpc::BehavioralHealth::Encounters.next_pcc_problem_number(bh_dfn, facility: bh_facility)
        }
      end
      cases["BehavioralHealth::Encounters.pcc_visit_display"] = -> { RpmsRpc::BehavioralHealth::Encounters.pcc_visit_display(bh_dfn, bh_pcc_visit) } if bh_pcc_visit
    end
    cases["BehavioralHealth::Encounters.screening_history"] = -> { RpmsRpc::BehavioralHealth::Encounters.screening_history(bh_dfn, **bh_range) }
    cases["BehavioralHealth::Encounters.wellness_activities"] = -> { RpmsRpc::BehavioralHealth::Encounters.wellness_activities(bh_dfn, **bh_range) }
    cases["BehavioralHealth::Encounters.visit_list"] = -> { RpmsRpc::BehavioralHealth::Encounters.visit_list(bh_dfn, **bh_range) }
    cases["BehavioralHealth::Encounters.visits_all_patients"] = -> { RpmsRpc::BehavioralHealth::Encounters.visits_all_patients(**bh_range) }
    cases["BehavioralHealth::Encounters.suicide_forms_all_patients"] = -> { RpmsRpc::BehavioralHealth::Encounters.suicide_forms_all_patients(**bh_range) }
    if bh_form_done
      done = bh_form_done[:ien]
      cases["BehavioralHealth.suicide_form"] = -> { RpmsRpc::BehavioralHealth.suicide_form(bh_dfn, done) }
      cases["BehavioralHealth.suicide_form_methods"] = -> { RpmsRpc::BehavioralHealth.suicide_form_methods(bh_dfn, done) }
      cases["BehavioralHealth.suicide_form_substances"] = -> { RpmsRpc::BehavioralHealth.suicide_form_substances(bh_dfn, done) }
      cases["BehavioralHealth.suicide_form_contributing_factors"] = -> { RpmsRpc::BehavioralHealth.suicide_form_contributing_factors(bh_dfn, done) }
      cases["BehavioralHealth::Encounters.suicide_form_other_information"] = lambda {
        RpmsRpc::BehavioralHealth::Encounters.suicide_form_other_information(bh_dfn, done)
      }
    end
    if bh_plan
      cases["BehavioralHealth.treatment_plan"] = -> { RpmsRpc::BehavioralHealth.treatment_plan(bh_dfn, bh_plan[:ien]) }
      cases["BehavioralHealth.treatment_plan_reviews"] = -> { RpmsRpc::BehavioralHealth.treatment_plan_reviews(bh_dfn, bh_plan[:ien]) }
      cases["BehavioralHealth.treatment_plan_participants"] = -> { RpmsRpc::BehavioralHealth.treatment_plan_participants(bh_dfn, bh_plan[:ien]) }
      cases["BehavioralHealth.treatment_plan_narrative"] = -> { RpmsRpc::BehavioralHealth.treatment_plan_narrative(bh_dfn, bh_plan[:ien]) }
    end
  end
  bh_povs = run.call("DdrFileman.lister(MHSS PROBLEM/POV)") { RpmsRpc::DdrFileman.lister(file: "9002012.2", fields: ".01", max: "1") }
  bh_pov = first_ien(bh_povs && bh_povs[:entries], :ien)
  cases["BehavioralHealth::Reference.pov_passes_to_pcc?"] = -> { RpmsRpc::BehavioralHealth::Reference.pov_passes_to_pcc?(bh_pov) } if bh_pov
  cases["BehavioralHealth::Reference.activity_code(\"12\")"] = -> { RpmsRpc::BehavioralHealth::Reference.activity_code("12") }
  cases["BehavioralHealth::Reference.patients(\"A\")"] = -> { RpmsRpc::BehavioralHealth::Reference.patients("A") }
  cases["BehavioralHealth::Reference.health_summary_types"] = -> { RpmsRpc::BehavioralHealth::Reference.health_summary_types }
  cases["BehavioralHealth::Reference.keys"] = -> { RpmsRpc::BehavioralHealth::Reference.keys }
  cases["BehavioralHealth::Reference.timeout"] = -> { RpmsRpc::BehavioralHealth::Reference.timeout(duz) }
  cases["BehavioralHealth::Reference.version_current?"] = -> { RpmsRpc::BehavioralHealth::Reference.version_current?("0.0") }
  cases["BehavioralHealth::Reference.field_codes(MHSS RECORD .33)"] = -> { RpmsRpc::BehavioralHealth::Reference.field_codes(9_002_011, ".33") }
  cases["BehavioralHealth::Reference.measurement_help(\"PHQ9\")"] = -> { RpmsRpc::BehavioralHealth::Reference.measurement_help("PHQ9") }
  cases["BehavioralHealth::Reference.measurement_validation(\"PHQ9\", out of range)"] = -> { RpmsRpc::BehavioralHealth::Reference.measurement_validation("PHQ9", "30") }
end
# The Behavioral Health reads run under AMHGRPC, which IHS gives only to BH staff: a role without it (the provider, since
# openrpms#1299) is refused them by design, so they run only as a role that holds it (README, Test roles).
unless ROLE.holds?(RpmsRpc::BehavioralHealth::CONTEXT)
  not_run = cases.keys.grep(/\ABehavioralHealth\./)
  not_run.each { |name| cases.delete(name) }
  puts "not run: #{not_run.join(', ')} (#{ROLE.name} does not hold #{RpmsRpc::BehavioralHealth::CONTEXT})" unless not_run.empty?
end
# Wrapped BSDX reads with a live spec and no catalogue case before (#957), the scheduler's work under BSDXRPC. The
# resource reads take the first resource the user may schedule, and the block and availability searches a weekday a
# week out. The discovered demo patient has no appointment, so the appointment reads take the first PATIENT (#2) on file
# with one (its APPOINTMENT multiple, ^DPT(DFN,"S")), and the patient lookup that patient's name (.01). Left out, each
# answering empty on the demo data, whose appointments were made outside Windows Scheduling: the appointment letter and
# cancellation letter lists and the appointment overlap check.
sched_resource = Array(run.call("Scheduling.resources") { RpmsRpc::Scheduling.resources }).first
sched_on_file = run.call("DdrFileman.lister(PATIENT with an appointment)") do
  RpmsRpc::DdrFileman.lister(file: "2", fields: ".01", flags: "IP", max: "1", screen: "I $D(^DPT(Y,\"S\"))")
end
sched_patient = Array(sched_on_file && sched_on_file[:entries]).first
sched_dfn, sched_name = sched_patient && [ sched_patient[:ien], sched_patient[:pieces].first ]
sched_day = today + 7
sched_day += 1 while sched_day.saturday? || sched_day.sunday?
cases["Scheduling.resources_by_user"] = -> { RpmsRpc::Scheduling.resources_by_user }
if sched_dfn
  cases["Scheduling.patient_appointments"] = -> { RpmsRpc::Scheduling.patient_appointments(sched_dfn) }
  cases["Scheduling.appointment_events"] = -> { RpmsRpc::Scheduling.appointment_events(sched_dfn) }
  cases["Scheduling.patient_lookup"] = -> { RpmsRpc::Scheduling.patient_lookup(sched_name) }
end
cases["Scheduling.schedule_users"] = -> { RpmsRpc::Scheduling.schedule_users }
cases["Scheduling.scheduling_manager?"] = -> { RpmsRpc::Scheduling.scheduling_manager? }
cases["Scheduling.user_resource_groups"] = -> { RpmsRpc::Scheduling.user_resource_groups }
cases["Scheduling.user_resource_group_members"] = -> { RpmsRpc::Scheduling.user_resource_group_members }
cases["Scheduling.wellness_handout_types"] = -> { RpmsRpc::Scheduling.wellness_handout_types }
if sched_resource
  nine = Time.new(sched_day.year, sched_day.month, sched_day.day, 9)
  cases["Scheduling.resource_letters"] = -> { RpmsRpc::Scheduling.resource_letters([ sched_resource[:id] ]) }
  cases["Scheduling.no_show_count"] = -> { RpmsRpc::Scheduling.no_show_count(sched_dfn, sched_resource[:hospital_location_id]) } if sched_dfn
  cases["Scheduling.access_block_overlaps"] = lambda {
    RpmsRpc::Scheduling.access_block_overlaps(resource: sched_resource[:name], start_time: nine, end_time: nine + 3600)
  }
  cases["Scheduling.availability"] = -> { RpmsRpc::Scheduling.availability(resources: sched_resource[:name], start_date: sched_day, end_date: sched_day + 6) }
end
# The discovered patient's name (LAST,FIRST), for the AGG and BMX reads that look a patient up by name.
pt_name = Array(pts).find { |p| p[:dfn].to_s == d.to_s }&.dig(:name).to_s
pt_last, pt_first = pt_name.split(",", 2)
# Wrapped AGG reads with a live spec and no catalogue case before (#957), the front desk's work under AGGRPC: the
# package's version, the division's registration parameters, the reports menu, the Mini Registration window's values for
# the discovered patient and the file its table field picks from (read from the window's definition), a look-up in the
# language file, the duplicate check on the discovered patient's name, AGZMENU (AG's menu key) and the insurers AG
# lists. The discovered demo patient has no coverage, so the coverage read takes the first MEDICAID ELIGIBLE (#9000004)
# entry's patient (.01), whose coverage AG builds from its three window reads. Left out, each answering empty on the
# demo data: the patient's other languages (no LANGUAGES ENTRY DATE on file) and the error screen (the stock FND^AGGEDCHK
# writes no data row, so it answers its header only). AGGRPC is the registration staff's, so a role without it (the
# provider) is not asked.
if ROLE.holds?(RpmsRpc::Agg::CONTEXT)
  agg_window = Array(run.call("Agg.window_definition(Mini Registration)") { RpmsRpc::Agg.window_definition(RpmsRpc::Agg::DEFAULT_WINDOW) })
  agg_table = agg_window.find { |f| f[:table] }&.dig(:table)
  agg_medicaid = run.call("DdrFileman.lister(MEDICAID ELIGIBLE)") do
    RpmsRpc::DdrFileman.lister(file: "9000004", fields: ".01", flags: "IP", max: "1")
  end
  agg_covered = Array(agg_medicaid && agg_medicaid[:entries]).map { |e| e[:pieces].first.to_s }.find { |dfn| dfn.match?(/\A[1-9]\d*\z/) }
  cases["Agg.version_info(\"AG\")"] = -> { RpmsRpc::Agg.version_info("AG") }
  cases["Agg.division_parameters"] = -> { RpmsRpc::Agg.division_parameters }
  cases["Agg.reports"] = -> { RpmsRpc::Agg.reports }
  cases["Agg.key_held(\"AGZMENU\")"] = -> { RpmsRpc::Agg.key_held("AGZMENU") }
  cases["Agg.window_values(Mini Registration)"] = -> { RpmsRpc::Agg.window_values(window: RpmsRpc::Agg::DEFAULT_WINDOW, dfn: d) }
  cases["Agg.table_entries(Mini Registration's table field)"] = -> { RpmsRpc::Agg.table_entries(agg_table) } if agg_table
  cases["Agg.table_lookup(LANGUAGE, \"ENGL\")"] = -> { RpmsRpc::Agg.table_lookup(file: RpmsRpc::PatientProfile::LANGUAGE_FILE, text: "ENGL") }
  if pt_first
    cases["Agg.registration_candidates"] = -> { RpmsRpc::Agg.registration_candidates({ "AGGPTLNM" => pt_last, "AGGPTFNM" => pt_first }) }
  end
  cases["Coverage.insurers"] = -> { RpmsRpc::Coverage.insurers }
  cases["Coverage.on_file(MEDICAID ELIGIBLE's patient)"] = -> { RpmsRpc::Coverage.on_file(agg_covered) } if agg_covered
else
  puts "not run: the AGG reads (#{ROLE.name} does not hold #{RpmsRpc::Agg::CONTEXT})"
end
# Wrapped BMX reads with a live spec and no catalogue case before (#957): the BMXNet library's own RPCs under BMXRPC,
# which IHS's .NET clients (registration, scheduling, behavioral health, iCare) call around their own. Every broker
# role's row holds BMXRPC, so they need no role gate. Who the user is (their name, facilities and keys, and whether
# they hold AGZMENU), the library's version and its keep-alive; the patient reads take the discovered patient by DFN,
# by name, and by the chart number the info read gives; the recent visits take the first VISIT on file's patient; the
# schema reads take PATIENT (#2) for its multiples, TRIBE (#9999999.03) for its fields and the files named PATIENT to
# PATIENTZ; the SQL reads a SELECT on the discovered patient's last name; the find, the signed-on user's own NEW PERSON
# (#200) entry.
bmx_user = client.signon_user.to_s
bmx_info = run.call("Bmx.patient_info") { RpmsRpc::Bmx.patient_info(d) }
bmx_chart = bmx_info&.dig(:hrn)
cases["Bmx.user_name"] = -> { RpmsRpc::Bmx.user_name(duz) }
cases["Bmx.facilities"] = -> { RpmsRpc::Bmx.facilities(duz) }
cases["Bmx.user_keys"] = -> { RpmsRpc::Bmx.user_keys(duz) }
cases["Bmx.holds_key?(\"AGZMENU\")"] = -> { RpmsRpc::Bmx.holds_key?("AGZMENU") }
cases["Bmx.version(\"BMX\")"] = -> { RpmsRpc::Bmx.version("BMX") }
cases["Bmx.alive?"] = -> { RpmsRpc::Bmx.alive? }
cases["Bmx.banner"] = -> { RpmsRpc::Bmx.banner(d) }
cases["Bmx.chart"] = -> { RpmsRpc::Bmx.chart(bmx_chart) } if bmx_chart
cases["Bmx.recent_visits"] = -> { RpmsRpc::Bmx.recent_visits(ctx[:visit_dfn] || d, max: 2) }
unless pt_name.empty?
  cases["Bmx.find_patients"] = -> { RpmsRpc::Bmx.find_patients(pt_name) }
  cases["Bmx.patients_from"] = -> { RpmsRpc::Bmx.patients_from(pt_name, count: 1) }
  cases["Bmx.patient_lookup"] = -> { RpmsRpc::Bmx.patient_lookup(pt_name) }
end
cases["Bmx.fields(TRIBE)"] = -> { RpmsRpc::Bmx.fields(9_999_999.03) }
cases["Bmx.multiples(PATIENT)"] = -> { RpmsRpc::Bmx.multiples(2) }
cases["Bmx.files(PATIENT to PATIENTZ)"] = -> { RpmsRpc::Bmx.files(from: "PATIENT", to: "PATIENTZ") }
# The last name goes into the SELECT as a literal, so only one of letters, spaces and hyphens does.
if pt_last.to_s.match?(/\A[A-Z][A-Z -]*\z/)
  bmx_sql = "SELECT NAME, SEX FROM PATIENT WHERE NAME LIKE '#{pt_last}%'"
  cases["Bmx.sql(the discovered patient's last name)"] = -> { RpmsRpc::Bmx.sql(bmx_sql) }
  cases["Bmx.sql_columns"] = -> { RpmsRpc::Bmx.sql_columns(bmx_sql) }
end
cases["Bmx.find(NEW PERSON, the signed-on user)"] = -> { RpmsRpc::Bmx.find(200, bmx_user, max: 1) } unless bmx_user.empty?

cases.each { |name, fn| run.call(name) { fn.call } }

begin
  client.disconnect
rescue StandardError
  nil
end

# --- evidence: per RPC, did the backend answer without a broker error? ------------------------
now = Time.now.utc.iso8601
outcomes = {}
results.flat_map { |r| r[:wire] }.each do |w|
  name = w[:rpc].to_s
  ok = %i[data no_data].include?(w[:reply])
  cur = outcomes[name]
  next if cur && cur["outcome"] == "ok"

  outcomes[name] = ok ? { "outcome" => "ok" } : { "outcome" => "error", "error" => w[:detail].to_s[0, 160] }
end
tally = results.group_by { |r| r[:verdict] }.transform_values(&:size)
# argv form, no shell: the checkout path may contain spaces. No git, or not a checkout -> no "@ rev".
rev = begin
  IO.popen([ "git", "-C", File.expand_path("../..", __dir__), "rev-parse", "--short", "HEAD" ], err: File::NULL, &:read).to_s.strip
rescue SystemCallError
  ""
end
run_meta = {
  "at" => now, "rpms_rpc" => "#{RpmsRpc::VERSION}#{rev.empty? ? '' : " @ #{rev}"}", "role" => ROLE.name.to_s,
  "context" => CONTEXT || "#{RpmsRpc::CiaClient::SIGNON_CONTEXT} (sign-on)", "cases" => results.size,
  "tally" => tally, "signons" => $signons
}
evidence = RpcCoverage.evidence_document(BACKEND, run_meta, outcomes)
problems = RpcCoverage.evidence_problems(evidence, secrets: [ ACCESS, VERIFY ], role: ROLE.name.to_s)
abort("!! refusing to write evidence: #{problems.join('; ')}") unless problems.empty?
FileUtils.mkdir_p(File.dirname(EVIDENCE))
File.write(EVIDENCE, RpcCoverage.evidence_json(evidence))
unless ENV["CASES"].to_s.empty?
  File.write(ENV["CASES"], results.map { |r|
    JSON.generate({ "case" => r[:case], "verdict" => r[:verdict], "error" => r[:error], "role" => ROLE.name.to_s,
                    "rpcs" => r[:wire].map { |w| { "rpc" => w[:rpc].to_s, "reply" => w[:reply].to_s } } }) + "\n"
  }.join)
end

puts
puts "cases: #{results.size}  #{tally.sort.map { |k, v| "#{k}=#{v}" }.join('  ')}"
puts "sign-ons: #{$signons} (1 + one per dropped session)"
puts "distinct RPCs sent: #{outcomes.size}  (answered: #{outcomes.count { |_, o| o['outcome'] == 'ok' }}, errored: #{outcomes.count { |_, o| o['outcome'] == 'error' }})"
puts "wrote #{EVIDENCE} (#{evidence['rpcs'].size} RPCs, this run only)"
puts "cases written to #{ENV['CASES']}" unless ENV["CASES"].to_s.empty?
