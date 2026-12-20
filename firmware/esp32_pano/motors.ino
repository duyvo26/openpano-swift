// ======================================================
// Motors: servo T (180° positional) + servo B (360° continuous)
// ======================================================

#include <ESP32Servo.h>
#include "config.h"

Servo servoT;
Servo servoB;

// T state
int angleT = SERVO_T_HOME;
int targetT = SERVO_T_HOME;
int stepDirT = 0;
bool movingT = false;
unsigned long lastStepT = 0;

// B state
bool movingB = false;
int dirB = 0;
int magB = SERVO_B_DEFAULT_MAG;
unsigned long bStartMs = 0;

void motorsInit() {
  servoT.attach(servoPinT);
  servoB.attach(servoPinB);
  servoT.write(SERVO_T_HOME);
  servoB.writeMicroseconds(SERVO_B_US_STOP);
  angleT = SERVO_T_HOME;
  targetT = SERVO_T_HOME;
  movingT = false;
  movingB = false;
}

// ── T ─────────────────────────────────────────────────
void startMoveT(int target) {
  target = constrain(target, SERVO_T_MIN, SERVO_T_MAX);
  if (target == angleT) {
    movingT = false;
    return;
  }
  targetT = target;
  stepDirT = (target > angleT) ? 1 : -1;
  lastStepT = millis();
  movingT = true;
}

void stepT() {
  if (!movingT) return;
  unsigned long now = millis();
  if (now - lastStepT < T_STEP_INTERVAL_MS) return;
  lastStepT = now;
  angleT += stepDirT;
  servoT.write(angleT);
  if (angleT == targetT) {
    servoT.write(targetT);
    angleT = targetT;
    movingT = false;
  }
}

// ── B ─────────────────────────────────────────────────
void startB(int dir, int mag) {
  if (dir == 0) { stopB(); return; }
  dir = dir > 0 ? 1 : -1;
  mag = constrain(mag, SERVO_B_MIN_MAG, SERVO_B_MAX_MAG);
  dirB = dir;
  magB = mag;
  int us = SERVO_B_US_STOP + dirB * magB * SERVO_B_US_PER_MAG;
  us = constrain(us, 1000, 2000);
  servoB.writeMicroseconds(us);
  movingB = true;
  bStartMs = millis();
}

void stopB() {
  servoB.writeMicroseconds(SERVO_B_US_STOP);
  movingB = false;
  dirB = 0;
}

void tickB() {
  if (movingB && millis() - bStartMs > SERVO_B_MAX_RUN_MS) {
    stopB();
  }
}

bool isTMoving() { return movingT; }
bool isBMoving() { return movingB; }
int getAngleT() { return angleT; }
