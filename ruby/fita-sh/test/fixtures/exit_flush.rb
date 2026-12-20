# frozen_string_literal: true

# The normal end sends what is in the queue (the queue's interval is 1 s, and the process ends before that).
require "fita"

Fita.init
Fita.info("last log")
