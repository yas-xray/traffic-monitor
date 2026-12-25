"""Run from repo root: python3 -m unittest discover -s tests."""
import importlib.util
import json
import os
import tempfile
import unittest
from datetime import date,timedelta
from pathlib import Path
from unittest.mock import patch

class TestTraffic(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        env=dict(STATE_DIRECTORY=self.temp.name,NIC='eth0',KEY='test-only')
        with patch.dict(os.environ,env):
            spec=importlib.util.spec_from_file_location('app',Path(__file__).resolve().parents[1]/'app.py')
            self.app=importlib.util.module_from_spec(spec)
            spec.loader.exec_module(self.app)

    def test_retention(self):
        self.app.configure(0)
        self.assertIn('DailyDays -1',self.app.cfg.read_text())
        self.assertIn('HourlyDays -1',self.app.cfg.read_text())
        self.assertEqual(self.app.keep(),0)
        self.app.configure(5)
        self.assertIn('HourlyDays 5',self.app.cfg.read_text())
        self.assertEqual(self.app.keep(),5)

    def test_daily_and_hourly(self):
        self.app.configure(5)
        today=date.today()
        def row(day,i):
            return dict(date=dict(year=day.year,month=day.month,day=day.day),time=dict(hour=i),rx=10+i,tx=20+i)
        raw=json.dumps(dict(interfaces=[dict(name='eth0',traffic=dict(day=[row(today-timedelta(days=i),0) for i in range(8)],hour=[row(today,i) for i in range(24)]))]))
        with patch.object(self.app,'run',return_value=raw):
            self.assertEqual(len(self.app.query()['rows']),6)
            self.assertEqual(len(self.app.query(today)['rows']),24)
            self.assertEqual(self.app.query(today)['rows'][23],[33,43])
            with self.assertRaises(ValueError):self.app.query(today-timedelta(days=6))

    def test_hourly_batch(self):
        self.app.configure(5)
        today=date.today()
        rows=[]
        for i in range(8):
            day=today-timedelta(days=i)
            for h in range(24):
                rows.append(dict(date=dict(year=day.year,month=day.month,day=day.day),time=dict(hour=h),rx=h,tx=h*2))
        raw=json.dumps(dict(interfaces=[dict(name='eth0',traffic=dict(hour=rows))]))
        with patch.object(self.app,'run',return_value=raw):
            result=self.app.query_hours(today-timedelta(days=7),today)
            self.assertEqual(len(result),6)
            self.assertEqual(result[str(today)][23],[23,46])
            with self.assertRaises(ValueError):self.app.query_hours(today-timedelta(days=8),today)

if __name__=='__main__':unittest.main()
