/*
 * Formal Promela model of Cirrus Logic CS4208 MacBook 8,1 concurrency,
 * runtime PM, system sleep (S3/S4 + aborted suspend), unsol jack callbacks,
 * snd_hda_jack_report_sync() serialization, 3-state accessory swaps in D0/D3,
 * debounce protocol, codec shutdown, and driver removal in
 * sound/hda/codecs/cirrus/cs420x.c.
 *
 * Verify (full exhaustive safety check):
 *   spin -a cs4208_mb81.pml && gcc -O2 -DSAFETY -DCOLLAPSE -o pan pan.c && \
 *     ./pan -m100000 -w26
 *
 * Fault-injection negative tests (each must trigger errors: 1):
 *   1) R4-M1 Shutdown verb-after-D3:
 *      spin -a -DINJECT_NO_SHUTDOWN_DRAIN cs4208_mb81.pml && \
 *        gcc -O2 -DSAFETY -o pan pan.c && ./pan -m100000
 *   2) R7-M3 Unplug jack report race:
 *      spin -a -DINJECT_UNBLOCKED_REPORT_SYNC cs4208_mb81.pml && \
 *        gcc -O2 -DSAFETY -o pan pan.c && ./pan -m100000
 *   3) R6-M1 Holding hs_mutex across 300-700 ms detection sleeps:
 *      spin -a -DINJECT_SLEEP_UNDER_LOCK cs4208_mb81.pml && \
 *        gcc -O2 -DSAFETY -o pan pan.c && ./pan -m100000
 *   4) R7-M2 Stale hs_detected cache across runtime D3 swap:
 *      spin -a -DINJECT_STALE_RUNTIME_CACHE cs4208_mb81.pml && \
 *        gcc -O2 -DSAFETY -o pan pan.c && ./pan -m100000
 *   5) R7-M1 Missing 500 ms debounce in post-register cs_init():
 *      spin -a -DINJECT_NO_INIT_DEBOUNCE cs4208_mb81.pml && \
 *        gcc -O2 -DSAFETY -o pan pan.c && ./pan -m100000
 *   6) SPIN-caught hp_cb() missing runtime PM ref (unplug-vs-D3-resume race):
 *      spin -a -DINJECT_NO_HP_CB_PM cs4208_mb81.pml && \
 *        gcc -O2 -DSAFETY -o pan pan.c && ./pan -m100000
 *   7) R9-M1/M2 cs_remove() UAF if core did not disable unsol (bind.c:165):
 *      spin -a -DINJECT_CORE_NO_DISABLE_UNSOL cs4208_mb81.pml && \
 *        gcc -O2 -DSAFETY -o pan pan.c && ./pan -m100000
 *   8) R9-L1 Pin 0x18 bitfield word concurrent RMW if pin 0x18 fires unsol:
 *      spin -a -DINJECT_SPURIOUS_PIN18_UNSOL cs4208_mb81.pml && \
 *        gcc -O2 -DSAFETY -o pan pan.c && ./pan -m100000
 */

/* Runtime PM states */
#define RPM_ACTIVE      0
#define RPM_SUSPENDING  1
#define RPM_SUSPENDED   2
#define RPM_RESUMING    3

/* External 3.5 mm jack accessory (3-state) */
#define ACC_NONE        0
#define ACC_3POLE       1   /* 3-pole headphone: hp_present=true, no mic */
#define ACC_TRRS        2   /* 4-pole TRRS headset: hp_present=true, has mic */

/* Shared codec / PM / driver state */
byte pm_status = RPM_SUSPENDED;
byte rpm_usage = 0;
bool rpm_disabled = true;       /* enabled by snd_hda_codec_register() */

bool codec_d0 = true;           /* set D0 in snd_hda_codec_device_new() */
bool codec_shut_down = false;   /* true after pm_runtime_force_suspend() on shutdown */
bool registered = false;
bool unsol_disabled = false;
bool unsol_active = false;
bool sys_shutting_down = false;
bool sys_pm_active = false;
bool lifecycle_done = false;

/* struct cs4208_mb81_data state */
bool mb81_freed = false;
bool gpio_mutex = false;
byte hs_owner = 0;              /* 0 = unlocked, _pid + 1 = owner */
byte gpio_cs = 0;
byte hs_cs = 0;

bool wq_frozen = false;
bool work_pending = false;
bool work_running = false;
bool work_disabled = false;
bool work_debounced = true;

bool hs_stop_comp = false;
bool hs_stopping = false;
byte hs_detecting = 0;
byte hs_seq = 0;
bool hs_mic_present = false;
#ifdef INJECT_STALE_RUNTIME_CACHE
bool hs_detected = false;
#endif

/* External hardware & CIR 0x1a switch state */
byte hw_acc = ACC_TRRS;
bool hw_switch_trrs = false;    /* true iff CIR 0x1a == CTIA/OMTP */

/* Pin 0x18 jack table & userspace-reported state */
bool jack18_sense = false;
bool jack18_dirty = false;
byte jack18_word_writers = 0;   /* R9-L1: detects concurrent RMW on jack_0x18 bitfield word */
#ifdef INJECT_UNBLOCKED_REPORT_SYNC
bool jack18_block_report = false;
#else
bool jack18_block_report = true; /* set in HDA_FIXUP_ACT_BUILD */
#endif
bool reported_mic = false;

/* Mutex helpers */
inline lock_gpio() {
	atomic { !gpio_mutex -> gpio_mutex = true; }
}

inline unlock_gpio() {
	gpio_mutex = false;
}

inline lock_hs() {
	atomic { hs_owner == 0 -> hs_owner = _pid + 1; }
}

inline unlock_hs() {
	atomic {
		assert(hs_owner == _pid + 1);
		hs_owner = 0;
	}
}

/* Workqueue helpers */
inline queue_work(debounced) {
	atomic {
		if
		:: !work_disabled ->
			work_pending = true;
			work_debounced = debounced;
		:: else -> skip;
		fi;
	}
}

inline cancel_work_async() {
	work_pending = false;
}

inline disable_work_sync() {
	atomic {
		work_disabled = true;
		work_pending = false;
	}
	(!work_running);
}

/* cs4208_mb81_sync_mic_jack() - called with hs_mutex held */
inline sync_mic_jack(do_report) {
	atomic {
		assert(hs_cs == 1);
		jack18_word_writers++;
		assert(jack18_word_writers == 1);
		jack18_sense = hs_mic_present;
	}
	atomic {
		assert(jack18_word_writers == 1);
		jack18_dirty = false;
		jack18_word_writers--;
		if
		:: do_report -> reported_mic = hs_mic_present;
		:: else -> skip;
		fi;
	}
}

/* snd_hda_jack_report_sync() - runs unlocked in jack core (jack.c:489) */
inline jack_report_sync() {
	bool tmp_sense;
	if
	:: jack18_dirty ->
		/* pin 0x18 has no mechanical switch; hardware read returns 0 */
		atomic {
			jack18_word_writers++;
			assert(jack18_word_writers == 1);
			jack18_sense = false;
		}
		atomic {
			assert(jack18_word_writers == 1);
			jack18_dirty = false;
			jack18_word_writers--;
		}
	:: else -> skip;
	fi;
	if
	:: !jack18_block_report ->
		/* Non-atomic read + report models jack.c:507-509 preemption window */
		tmp_sense = jack18_sense;
		reported_mic = tmp_sense;
	:: else -> skip;
	fi;
}

/* cs4208_mb81_update_gpio() */
inline update_gpio() {
	assert(!mb81_freed);
	lock_gpio();
	atomic {
		gpio_cs++;
		assert(gpio_cs == 1);
		assert(!mb81_freed);
		gpio_cs--;
	}
	unlock_gpio();
}

/* cs_init() */
inline do_cs_init() {
	assert(!mb81_freed);
	assert(codec_d0 && !codec_shut_down);

	lock_hs();
	atomic {
		hs_cs++;
		assert(hs_cs == 1);
		assert(codec_d0 && !codec_shut_down && !mb81_freed);
		hs_cs--;
	}
	unlock_hs();

	/* snd_hda_gen_init() calls mic_autoswitch_hook without hs_mutex */
	lock_hs();
	atomic {
		hs_cs++;
		assert(hs_cs == 1);
		sync_mic_jack(false);
		hs_cs--;
	}
	unlock_hs();

	update_gpio();

	lock_hs();
	atomic {
		hs_cs++;
		assert(hs_cs == 1);
		assert(codec_d0 && !codec_shut_down && !mb81_freed);
		if
		:: hw_acc == ACC_NONE ->
			hs_seq = (hs_seq + 1) & 3;
			hs_mic_present = false;
			hw_switch_trrs = false;
#ifdef INJECT_STALE_RUNTIME_CACHE
			hs_detected = false;
#endif
			sync_mic_jack(true);
#ifdef INJECT_STALE_RUNTIME_CACHE
		:: hw_acc != ACC_NONE && hs_detected ->
			/* Buggy cached runtime resume (Review 7 M2): skips re-detection */
			hw_switch_trrs = hs_mic_present;
			sync_mic_jack(true);
#endif
		:: else ->
			/*
			 * Set safe 3-pole HW default and always re-verify after 500 ms
			 * debounce (or 100 ms poll while boot probe has PM disabled).
			 */
			hw_switch_trrs = false;
			sync_mic_jack(true);
			if
			:: !hs_stopping && hs_detecting == 0 ->
				hs_seq = (hs_seq + 1) & 3;
#ifdef INJECT_NO_INIT_DEBOUNCE
				/* Buggy Review 7 M1: post-register cs_init() queues delay=0 */
				if
				:: rpm_disabled -> queue_work(true);
				:: else -> queue_work(false);
				fi;
#else
				queue_work(true);
#endif
			:: else -> skip;
			fi;
		fi;
		hs_cs--;
	}
	unlock_hs();
}

/* cs_suspend() - uniform for runtime suspend, system suspend, and shutdown */
inline do_cs_suspend() {
	assert(!mb81_freed);
	if
	:: sys_shutting_down ->
#ifndef INJECT_NO_SHUTDOWN_DRAIN
		hs_stopping = true;
		hs_stop_comp = true;
#endif
	:: else -> skip;
	fi;

	cancel_work_async();
#ifndef INJECT_NO_SHUTDOWN_DRAIN
	lock_hs();
	atomic {
		assert(hs_cs == 0);
		hs_seq = (hs_seq + 1) & 3;
		if
		:: sys_shutting_down ->
			hs_mic_present = false;
#ifdef INJECT_STALE_RUNTIME_CACHE
			hs_detected = false;
#endif
		:: else -> skip;
		fi;
	}
	unlock_hs();
#endif
}

/* hda_codec_runtime_resume() body (caller already transitioned to RPM_RESUMING) */
inline do_runtime_resume() {
	codec_d0 = true;
	/* snd_hda_jack_set_dirty_all() at codec.c:2914 */
	atomic {
		jack18_word_writers++;
		assert(jack18_word_writers == 1);
		jack18_dirty = true;
	}
	atomic {
		assert(jack18_word_writers == 1);
		jack18_word_writers--;
	}
	do_cs_init();
	jack_report_sync();  /* snd_hda_jack_report_sync() at codec.c:2922 */
	pm_status = RPM_ACTIVE;
}

/* hda_codec_runtime_suspend() body (caller already transitioned to RPM_SUSPENDING) */
inline do_runtime_suspend() {
	do_cs_suspend();
	codec_d0 = false;
	pm_status = RPM_SUSPENDED;
}

/*
 * Process 1: Freezable workqueue running cs4208_mb81_hs_detect_work()
 */
active proctype Workqueue() {
	bool pm_err;
	byte runs = 0;
	byte my_seq;
	bool my_debounced;
	byte acc_now;

	do
	:: (runs < 2) && work_pending && !wq_frozen && !work_disabled ->
		atomic {
			if
			:: work_pending && !wq_frozen && !work_disabled ->
				work_pending = false;
				my_debounced = work_debounced;
				work_running = true;
				runs++;
			:: else -> goto loop_end;
			fi;
		}

		assert(!mb81_freed);
		if
		:: hs_stopping || sys_shutting_down ->
			goto work_done;
		:: else -> skip;
		fi;

		hs_detecting++;

		if
		:: rpm_disabled ->
			hs_detecting--;
			queue_work(true);
			goto work_done;
		:: else -> skip;
		fi;

		/*
		 * snd_hda_power_up() -> rpm_resume() (drivers/base/power/runtime.c:802)
		 */
		pm_err = false;
		atomic {
			rpm_usage++;
		}
		atomic {
			if
			:: rpm_disabled && pm_status == RPM_ACTIVE ->
				skip;
			:: rpm_disabled && pm_status != RPM_ACTIVE ->
				pm_err = true;
			:: !rpm_disabled && pm_status == RPM_ACTIVE ->
				skip;
			:: !rpm_disabled && pm_status == RPM_SUSPENDED ->
				pm_status = RPM_RESUMING;
				goto need_resume;
			fi;
		}
		goto after_pm_up;

need_resume:
		do_runtime_resume();

after_pm_up:
		if
		:: pm_err -> goto out_pm;
		:: else -> skip;
		fi;

		/* Critical section under hs_mutex (released across sleeps) */
		lock_hs();
		if
		:: !hs_stopping ->
			my_seq = hs_seq;
			hs_cs++;
			assert(hs_cs == 1);
			assert(codec_d0 && !codec_shut_down && !mb81_freed);

			if
			:: hw_acc == ACC_NONE ->
				hs_mic_present = false;
				hw_switch_trrs = false;
#ifdef INJECT_STALE_RUNTIME_CACHE
				hs_detected = false;
#endif
				sync_mic_jack(true);
				hs_cs--;
				goto unlock_done;
			:: else -> skip;
			fi;

			/* Invariant 3 (R7-M1): insertion/resume detection must be debounced */
			assert(my_debounced);

			/* Step 1: release hs_mutex across HSBIAS ramp sleep */
#ifndef INJECT_SLEEP_UNDER_LOCK
			hs_cs--;
			unlock_hs();
#endif
			/* Invariant 1 (R6-M1): never hold hs_mutex across detection sleeps */
			assert(hs_owner != _pid + 1);
			if
			:: hs_stop_comp -> skip;
			:: !hs_stop_comp -> skip;
			fi;
#ifndef INJECT_SLEEP_UNDER_LOCK
			lock_hs();
#endif
			if
			:: hs_stopping || hs_seq != my_seq -> goto abort_check;
			:: else -> skip;
			fi;

			/* Step 2: COEF auto-detect verb + release hs_mutex across sleep */
#ifndef INJECT_SLEEP_UNDER_LOCK
			hs_cs++;
			assert(hs_cs == 1);
#endif
			assert(codec_d0 && !codec_shut_down && !mb81_freed);
#ifndef INJECT_SLEEP_UNDER_LOCK
			hs_cs--;
			unlock_hs();
#endif
			assert(hs_owner != _pid + 1);
			if
			:: hs_stop_comp -> skip;
			:: !hs_stop_comp -> skip;
			fi;
#ifndef INJECT_SLEEP_UNDER_LOCK
			lock_hs();
#endif
			if
			:: hs_stopping || hs_seq != my_seq -> goto abort_check;
			:: else -> skip;
			fi;

			/* Re-verify plug presence right before committing (Review 7 Low #117) */
#ifndef INJECT_SLEEP_UNDER_LOCK
			hs_cs++;
			assert(hs_cs == 1);
#endif
			assert(codec_d0 && !codec_shut_down && !mb81_freed);
			acc_now = hw_acc;
			if
			:: acc_now == ACC_NONE ->
				hs_mic_present = false;
				hw_switch_trrs = false;
#ifdef INJECT_STALE_RUNTIME_CACHE
				hs_detected = false;
#endif
				sync_mic_jack(true);
				hs_cs--;
				goto unlock_done;
			:: acc_now == ACC_3POLE ->
				hs_mic_present = false;
				hw_switch_trrs = false;
#ifdef INJECT_STALE_RUNTIME_CACHE
				hs_detected = true;
#endif
				sync_mic_jack(true);
				hs_cs--;
				goto unlock_done;
			:: else -> /* ACC_TRRS */
				hs_mic_present = true;
				hw_switch_trrs = true;
#ifdef INJECT_STALE_RUNTIME_CACHE
				hs_detected = true;
#endif
				sync_mic_jack(true);
				hs_cs--;
				goto unlock_done;
			fi;

abort_check:
			if
			:: !hs_stopping ->
				/* Restore pin 0x18 + reset HW detector; do NOT report if superseded */
#ifndef INJECT_SLEEP_UNDER_LOCK
				hs_cs++;
				assert(hs_cs == 1);
#endif
				assert(codec_d0 && !codec_shut_down && !mb81_freed);
				hw_switch_trrs = false;
				hs_cs--;
			:: else ->
				hs_mic_present = false;
#ifdef INJECT_STALE_RUNTIME_CACHE
				hs_detected = false;
#endif
			fi;
		:: else -> skip;
		fi;
unlock_done:
		unlock_hs();

out_pm:
		hs_detecting--;
		rpm_usage--;

work_done:
		atomic {
			my_seq = 0;
			acc_now = 0;
			my_debounced = false;
			pm_err = false;
			work_running = false;
		}
loop_end:
		skip;

	:: lifecycle_done && (runs >= 2 || !work_pending || work_disabled || wq_frozen) ->
		break;
	od;
}

/*
 * Process 2: Bus unsol workqueue (hp_cb + snd_hda_jack_report_sync)
 */
active proctype UnsolJack() {
	byte events = 0;
	bool pm_err;

	do
	:: (events < 2) && registered && !unsol_disabled && !sys_pm_active && !lifecycle_done ->
		atomic {
			if
			:: !unsol_disabled && !sys_pm_active && !lifecycle_done ->
				unsol_active = true;
				events++;
			:: else -> goto unsol_skip;
			fi;
		}
		assert(!mb81_freed);
#ifndef INJECT_NO_HP_CB_PM
		/*
		 * cs_unsol_event() (and hda_jackpoll_work() at codec.c:649) pins
		 * runtime PM across the entire jack dispatch + snd_hda_jack_report_sync()
		 * so jack callbacks and jack_0x18 updates cannot overlap RPM_RESUMING
		 * (snd_hda_jack_set_dirty_all() -> cs_init()) and lock order stays
		 * strictly runtime PM -> hs_mutex.
		 */
		pm_err = false;
		atomic {
			rpm_usage++;
		}
		atomic {
			if
			:: rpm_disabled && pm_status == RPM_ACTIVE ->
				skip;
			:: rpm_disabled && pm_status != RPM_ACTIVE ->
				pm_err = true;
			:: !rpm_disabled && pm_status == RPM_ACTIVE ->
				skip;
			:: !rpm_disabled && pm_status == RPM_SUSPENDED ->
				pm_status = RPM_RESUMING;
				goto unsol_resume;
			fi;
		}
		goto unsol_after_pm;
unsol_resume:
		do_runtime_resume();
unsol_after_pm:
		if
		:: pm_err -> goto unsol_pm_down;
		:: else -> skip;
		fi;
#endif
		if
		:: /* hp_cb: physically plug or unplug accessory */
			if
			:: hw_acc == ACC_NONE ->
				if
				:: hw_acc = ACC_3POLE;
				:: hw_acc = ACC_TRRS;
				fi;
			:: else ->
				hw_acc = ACC_NONE;
			fi;
			update_gpio();
			if
			:: !hs_stopping ->
#ifdef INJECT_UNBLOCKED_REPORT_SYNC
				/* Old buggy path: async delay=0 on unplug races report_sync */
				queue_work(true);
#else
				if
				:: hw_acc != ACC_NONE ->
					lock_hs();
					hs_seq = (hs_seq + 1) & 3;
					unlock_hs();
					queue_work(true);
				:: else ->
					cancel_work_async();
					lock_hs();
					atomic {
						hs_cs++;
						assert(hs_cs == 1);
						assert(codec_d0 && !codec_shut_down && !mb81_freed);
						hs_seq = (hs_seq + 1) & 3;
						hs_mic_present = false;
						hw_switch_trrs = false;
#ifdef INJECT_STALE_RUNTIME_CACHE
						hs_detected = false;
#endif
						sync_mic_jack(true);
						hs_cs--;
					}
					unlock_hs();
				fi;
#endif
			:: else -> skip;
			fi;
			/* snd_hda_jack_unsol_event() always follows with report_sync */
			jack_report_sync();
		:: /* mic_autoswitch_hook */
			assert(!mb81_freed);
			lock_hs();
			hs_cs++;
			assert(hs_cs == 1);
			assert(!mb81_freed);
			sync_mic_jack(false);
			hs_cs--;
			unlock_hs();
		:: /* jackpoll_work: snd_hda_jack_poll_all() -> jack_report_sync() */
			jack_report_sync();
#ifdef INJECT_SPURIOUS_PIN18_UNSOL
		:: /* R9-L1 negative test: spurious unsol on pin 0x18 writes jack_dirty unlocked */
			atomic {
				jack18_word_writers++;
				assert(jack18_word_writers == 1);
				jack18_dirty = true;
			}
			atomic {
				assert(jack18_word_writers == 1);
				jack18_word_writers--;
			}
			jack_report_sync();
#endif
		fi;
#ifndef INJECT_NO_HP_CB_PM
unsol_pm_down:
		atomic {
			pm_err = false;
			rpm_usage--;
		}
#endif
		unsol_active = false;
unsol_skip:
		skip;
	:: lifecycle_done || unsol_disabled ->
		break;
	od;
}

/*
 * Process 3: Runtime PM autosuspend + D3 accessory swap & audio/STATESTS wake
 */
active proctype RuntimePM() {
	byte cycles = 0;
	byte d3_swaps = 0;

	do
	:: (cycles < 1) && registered && !rpm_disabled && !sys_pm_active &&
	   !lifecycle_done && pm_status == RPM_ACTIVE && rpm_usage == 0 ->
		atomic {
			if
			:: !rpm_disabled && !sys_pm_active &&
			   pm_status == RPM_ACTIVE && rpm_usage == 0 ->
				pm_status = RPM_SUSPENDING;
				cycles++;
			:: else -> goto rpm_skip;
			fi;
		}
		do_runtime_suspend();
rpm_skip:
		skip;

	:: (d3_swaps < 1) && registered && !rpm_disabled && !sys_pm_active &&
	   !lifecycle_done && pm_status == RPM_SUSPENDED ->
		/*
		 * User swaps or unplugs/plugs accessory while codec is in D3
		 * (no unsol event fires during D3), then audio open or STATESTS
		 * triggers runtime resume.
		 */
		atomic {
			if
			:: !rpm_disabled && !sys_pm_active && !lifecycle_done &&
			   pm_status == RPM_SUSPENDED ->
				pm_status = RPM_RESUMING;
				d3_swaps++;
				if
				:: hw_acc = ACC_3POLE;
				:: hw_acc = ACC_NONE;
				:: hw_acc = ACC_TRRS;
				fi;
			:: else -> goto wake_skip;
			fi;
		}
		do_runtime_resume();
wake_skip:
		skip;

	:: lifecycle_done ->
		break;
	od;
}

/*
 * Process 4: System PM (S3 active, S3 direct-complete, S4 freeze/thaw, aborted suspend)
 */
active proctype SysPM() {
	bool direct_complete = false;
	bool was_suspended = false;

	if
	:: /* Skip system PM in some traces */
		skip;
	:: (registered && !lifecycle_done) ->
		atomic {
			if
			:: !lifecycle_done -> sys_pm_active = true;
			:: else -> goto syspm_exit;
			fi;
		}
		wq_frozen = true;
		(!work_running);
		(!unsol_active);

		atomic {
			rpm_usage++;
			direct_complete = (pm_status == RPM_SUSPENDED);
		}

		if
		:: direct_complete ->
			skip;
		:: !direct_complete ->
			if
			:: /* Normal S3/S4 suspend -> resume */
				atomic {
					if
					:: pm_status == RPM_ACTIVE ->
						pm_status = RPM_SUSPENDING;
						was_suspended = false;
					:: else ->
						was_suspended = true;
					fi;
				}
				if
				:: !was_suspended -> do_runtime_suspend();
				:: else -> skip;
				fi;

				if
				:: !was_suspended ->
					pm_status = RPM_RESUMING;
					do_runtime_resume();
				:: else -> skip;
				fi;
			:: /* Aborted suspend while active */
				skip;
			fi;
		fi;

		rpm_usage--;
		wq_frozen = false;
		sys_pm_active = false;
	fi;
syspm_exit:
	skip;
}

/*
 * Process 5: Codec lifecycle (boot probe -> register -> quiescent check -> shutdown OR remove)
 */
active proctype Lifecycle() {
	bool was_active;

	/* 1. Boot probe: cs_init() runs before pm_runtime_enable() & registered */
	do_cs_init();

	/* 2. Probe failure before registration (R9-M1) OR normal registration */
	if
	:: /* Probe error path: cs_codec_probe() calls cs_remove() while registered == false */
		hs_stopping = true;
		hs_stop_comp = true;
		disable_work_sync();
		mb81_freed = true;
		lifecycle_done = true;
		goto lifecycle_end;
	:: /* snd_hda_codec_register(): enable runtime PM, then set registered */
		atomic {
			pm_status = RPM_ACTIVE;
			rpm_disabled = false;
			registered = true;
		}
	fi;

	/* 3. Allow concurrent events, then tear down via shutdown OR remove */
	(!sys_pm_active);
	atomic {
		(!sys_pm_active);
		lifecycle_done = true;
	}

	/*
	 * Invariant 2 (R1-M2, R2-M2, R7-M2, R7-M3):
	 * In any quiescent active state (no unsol or detection work running/pending),
	 * userspace jack state and CIR 0x1a hardware switch must match the physical
	 * accessory currently plugged in.
	 */
	if
	:: (pm_status == RPM_ACTIVE && !unsol_active &&
	    !work_running && !work_pending) ->
		assert(reported_mic == (hw_acc == ACC_TRRS));
		assert(hw_switch_trrs == (hw_acc == ACC_TRRS));
	:: else -> skip;
	fi;

	if
	:: /* Path A: snd_hda_codec_shutdown() -> pm_runtime_force_suspend() */
		sys_shutting_down = true;
		unsol_disabled = true;
		(!unsol_active);

		atomic {
			if
			:: pm_status == RPM_ACTIVE ->
				rpm_disabled = true;
				was_active = true;
			:: pm_status == RPM_SUSPENDED ->
				rpm_disabled = true;
				was_active = false;
			fi;
		}
		if
		:: was_active ->
			do_runtime_suspend();
		:: else -> skip;
		fi;
		codec_shut_down = true;

	:: /* Path B: device_release_driver() -> hda_codec_driver_remove() -> cs_remove() */
		atomic {
			rpm_usage++;
		}
		atomic {
			if
			:: pm_status == RPM_ACTIVE ->
				skip;
			:: pm_status == RPM_SUSPENDED ->
				pm_status = RPM_RESUMING;
				goto remove_resume;
			fi;
		}
		goto remove_active;
remove_resume:
		do_runtime_resume();
remove_active:
#ifndef INJECT_CORE_NO_DISABLE_UNSOL
		/* hda_codec_driver_remove() (bind.c:165-166) disables & flushes unsol/jackpoll */
		unsol_disabled = true;
		(!unsol_active);
#endif
		hs_stopping = true;
		hs_stop_comp = true;
		disable_work_sync();
		mb81_freed = true;
		rpm_disabled = true;
		rpm_usage--;
	fi;
lifecycle_end:
	skip;
}
