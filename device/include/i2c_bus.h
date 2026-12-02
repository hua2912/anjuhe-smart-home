#ifndef __I2C_BUS_H__
#define __I2C_BUS_H__

/*
 * I2C0_M2 总线互斥。
 *
 * SHT30(0x44) / BH1750(0x23) / MPU6050(0x68) 共用这条总线，而 FR-2.5 的跌倒判定
 * 线程会以 100Hz 持续读 MPU6050，与主线程读温湿度/光照天然并发。
 * 底层 hal_iot_i2c.c 的 IoTI2cWrite/Read 只是直接转发给 LzI2cWrite/LzI2cRead，
 * 没有任何锁；一次「写寄存器地址 + 读数据」若被另一个线程插入，轻则读到错数据，
 * 重则 I2C 状态机错位。所以模块内所有 I2C 事务都要用这把锁串行化。
 *
 * 用法：把「写 + 读」这一对操作整个包在 lock/unlock 之间，不要只锁一半。
 * 单次事务约 0.3~0.5ms（400kHz），100Hz 采样下总线占用约 4%，不会拖慢主线程。
 */

/* 创建互斥锁。必须在任何 I2C 事务之前调用（已放在 i2c_dev_init 里）。 */
void i2c_bus_init(void);

/* 获取/释放总线锁。未初始化时为空操作，不会死锁。 */
void i2c_bus_lock(void);
void i2c_bus_unlock(void);

#endif /* __I2C_BUS_H__ */
