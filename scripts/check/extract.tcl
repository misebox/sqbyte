# SQLite の .test を動かし、実行した SQL を順に書き出す
# 使い方: tclsh extract.tcl FILE.test OUTPUT.sql
package require sqlite3

set test_path [file normalize [lindex $argv 0]]
set output [open [lindex $argv 1] w]
fconfigure $output -encoding utf-8
set testdir [file dirname $test_path]
set argv0 $test_path
set argv {}
rename source original_source
rename sqlite3 original_sqlite3
rename exit original_exit

proc finish {} {
  close $::output
  original_exit 0
}
proc exit {args} { finish }
proc finish_test {} { finish }

# FROM 句などに現れる Tcl 変数を、値のリテラルに置き換える
proc literal {value} {
  if {[string is wideinteger -strict $value] || [string is double -strict $value]} { return $value }
  return "'[string map {' ''} $value]'"
}

proc substitute {sql level} {
  set result ""
  while {[regexp -indices {[$:@]([A-Za-z_][A-Za-z0-9_]*)(\([^)]*\))?} $sql whole name index]} {
    append result [string range $sql 0 [expr {[lindex $whole 0] - 1}]]
    set variable [string range $sql {*}$name]
    if {[lindex $index 0] >= 0} { append variable [string range $sql {*}$index] }
    upvar #$level $variable value
    append result [expr {[info exists value] ? [literal $value] : "NULL"}]
    unset -nocomplain value
    upvar 0 unused_$level value
    set sql [string range $sql [expr {[lindex $whole 1] + 1}] end]
  }
  return $result$sql
}

proc log_sql {sql} {
  set sql [string trim $sql]
  if {$sql eq ""} return
  puts $::output $sql
  puts $::output "--=="
}

proc open_database {} {
  catch {real_db close}
  original_sqlite3 real_db :memory:
  catch {real_db config dqs_dml 1; real_db config dqs_ddl 1}
  puts $::output "--==reset"
}

# 2 つ目以降の接続を使うテストは、そこまでの SQL だけを残す
proc sqlite3 {args} {
  if {[lindex $args 0] ne "db"} finish
  open_database
}

proc db {command args} {
  switch -- $command {
    eval - one - onecolumn - exists {
      while {[string match -* [lindex $args 0]]} { set args [lrange $args 1 end] }
      set sql [lindex $args 0]
      set level [expr {[info level] - 1}]
      if {[string match {*[$:@]*} $sql]} { set sql [substitute $sql $level] }
      log_sql $sql
      if {$command ne "eval" || [llength $args] == 1} { return [real_db $command $sql] }
      return [uplevel 1 [list real_db eval $sql {*}[lrange $args 1 end]]]
    }
    transaction {
      uplevel 1 [lindex $args end]
    }
    close { return }
    func - function - collate { finish }
    default { return [real_db $command {*}$args] }
  }
}

proc execsql {sql {connection db}} {
  if {$connection ne "db"} finish
  uplevel 1 [list db eval $sql]
}
proc execsql2 {sql} {
  set result {}
  db eval $sql row { foreach name $row(*) { lappend result $name $row($name) } }
  return $result
}
proc catchsql {sql {connection db}} {
  if {$connection ne "db"} finish
  set code [catch {uplevel 1 [list db eval $sql]} message]
  list $code $message
}
proc do_test {name script {expected ""}} { catch {uplevel #0 $script} }
proc do_execsql_test {args} {
  if {[lindex $args 0] eq "-db"} finish
  catch {uplevel 1 [list db eval [lindex $args 1]]}
}
proc do_catchsql_test {name sql args} { catch {uplevel 1 [list db eval $sql]} }
proc do_timed_execsql_test {args} { uplevel 1 [list do_execsql_test {*}$args] }
proc reset_db {} { open_database }
proc integrity_check {args} { db eval {PRAGMA integrity_check} }
proc do_eqp_test {args} {}
proc do_searchcount_test {name sql args} { catch {db eval $sql} }
proc ifcapable {expression script {keyword ""} {otherwise ""}} {
  # 抜き出す対象は標準の構成だけなので、否定を含む条件は偽とみなす
  if {[string match *!* $expression]} { uplevel 1 $otherwise } else { uplevel 1 $script }
}
proc capable {args} { return 1 }
proc source {path} {
  if {[file tail $path] eq "tester.tcl"} return
  uplevel #0 [list original_source $path]
}
proc forcedelete {args} {}
proc delete_file {args} {}
proc set_test_counter {args} { return 0 }
proc working_64bit_int {} { return 1 }
proc optimization_control {args} {}
proc extra_schema_checks {args} {}
proc unknown {args} { error "unknown command" }

set testprefix test
set SQLITE_MAX_LENGTH 1000000000
array set sqlite_options {}
set sqlite_search_count 0
set sqlite_sort_count 0
set sqlite_like_count 0
set sqlite_found_count 0
set sqlite_open_file_count 0
set tcl_platform(platform) unix

open_database
catch {original_source $test_path}
finish
