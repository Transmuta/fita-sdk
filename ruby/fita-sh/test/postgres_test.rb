# frozen_string_literal: true

require_relative "test_helper"

# What a Postgres error says, with the shape of the pg gem (the real one, against a real Postgres, is in ruby/jobs): its code
# and names go, and the row's values never do.
class PostgresTest < ClientTest
  module FakePG
    class Result
      PG_DIAG_SEVERITY_NONLOCALIZED = 86
      PG_DIAG_SQLSTATE = 67
      PG_DIAG_MESSAGE_PRIMARY = 77
      PG_DIAG_MESSAGE_DETAIL = 68
      PG_DIAG_SCHEMA_NAME = 115
      PG_DIAG_TABLE_NAME = 116
      PG_DIAG_COLUMN_NAME = 99
      PG_DIAG_CONSTRAINT_NAME = 110

      def initialize(fields) = @fields = fields
      def error_field(code) = @fields[code]
    end

    class Error < StandardError
      attr_accessor :result
    end
  end

  PRIMARY = "duplicar valor da chave viola a restrição de unicidade \"people_email\""

  def setup
    super
    Object.const_set(:PG, FakePG)
  end

  def teardown
    Object.__send__(:remove_const, :PG)
    super
  end

  # in the server's language, which translates the names of the parts too
  def broken
    error = FakePG::Error.new("ERRO:  #{PRIMARY}\nDETALHE:  Chave (email)=(ana@example.com) já existe.\n")
    error.result = FakePG::Result.new({ 86 => "ERROR", 67 => "23505", 77 => PRIMARY, 68 => "Chave (email)=(ana@example.com)",
                                        115 => "public", 116 => "people", 110 => "people_email" })
    error
  end

  def wrapped
    raise broken
  rescue FakePG::Error => e
    begin
      raise "PG::UniqueViolation: #{e.message}"
    rescue RuntimeError => copy
      copy
    end
  end

  def test_the_code_and_the_names_go_through_the_wrapping_and_the_row_does_not
    c = start
    c.capture_error(wrapped)
    c.error("could not save", wrapped)
    c.flush(3)
    event, = @ingest.events
    assert_equal({ "error.code" => "23505", "error.severity" => "ERROR", "error.schema" => "public", "error.table" => "people",
                   "error.constraint" => "people_email" }, event["extra"])
    assert_equal ["ERRO:  #{PRIMARY}", "PG::UniqueViolation: ERRO:  #{PRIMARY}"],
                 event["exception"]["values"].map { |v| v["value"] }
    assert_equal "23505", @ingest.items("/v1/logs").first["error"]["cause"]["code"]
    sent = %w[/api/1/envelope/ /v1/logs].flat_map { |path| @ingest.at(path).map(&:body) }.join
    refute_includes sent, "ana@example.com"
  end

  def test_the_connection_that_failed_keeps_its_message
    text = "connection to server failed: Connection refused\n\tIs the server running?\n"
    assert_equal text, Fita::Errors.message_of(FakePG::Error.new(text))
  end

  def test_the_lines_of_any_other_error_stay
    assert_equal "ERROR:  a\nDETAIL:  b", Fita::Errors.message_of(RuntimeError.new("ERROR:  a\nDETAIL:  b"))
  end
end
