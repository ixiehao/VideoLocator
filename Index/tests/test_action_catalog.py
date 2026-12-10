import sqlite3
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import action_catalog
import video_index


class ActionCatalogTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(':memory:')
        self.db.row_factory = sqlite3.Row
        self.db.execute('PRAGMA foreign_keys=ON')
        self.db.executescript(video_index.SCHEMA + action_catalog.SCHEMA)
        self.db.execute("INSERT INTO sources VALUES (1,'/tmp/test')")
        for ident in (1, 2):
            self.db.execute('INSERT INTO assets VALUES (?,?,?)',(ident,str(ident)*64,100))
            self.db.execute('INSERT INTO locations VALUES (?,?,?,?,?,?,?,?,?)',
                            (1,f'{ident}.mp4',f'{ident}.mp4',ident,1,ident,1,1,'present'))
            self.db.execute('INSERT INTO action_assets VALUES (?,?,?,?)',
                            (action_catalog.ENGINE,action_catalog.key_for('oral'),ident,60))
        key=action_catalog.key_for('oral')
        self.db.executemany('INSERT INTO action_windows VALUES (?,?,?,?,?)',[
            (action_catalog.ENGINE,key,1,4.0,'match'),
            (action_catalog.ENGINE,key,1,6.0,'match'),
            (action_catalog.ENGINE,key,1,25.0,'uncertain'),
            (action_catalog.ENGINE,key,2,12.0,'uncertain'),
        ])
        self.addCleanup(self.db.close)

    def test_unparseable_response_is_uncertain(self):
        self.assertEqual(action_catalog.parse_choice('A'), 'match')
        self.assertEqual(action_catalog.parse_choice('B.'), 'none')
        self.assertEqual(action_catalog.parse_choice('A or B'), 'uncertain')
        self.assertEqual(action_catalog.parse_choice(''), 'uncertain')

    def test_review_results_are_explicit_and_optional(self):
        confirmed=action_catalog.find(self.db,'oral',None,0,False)
        self.assertEqual(confirmed['total'],1)
        self.assertEqual(confirmed['videos'][0]['hit_times'],[4.0])
        self.assertEqual(confirmed['videos'][0]['review_times'],[])
        all_results=action_catalog.find(self.db,'oral',None,0,True)
        self.assertEqual(all_results['total'],2)
        self.assertEqual(all_results['videos'][0]['hit_times'],[4.0,25.0])
        self.assertEqual(all_results['videos'][0]['review_times'],[25.0])
        self.assertTrue(all_results['videos'][1]['action_uncertain'])

    def test_actions_are_isolated(self):
        self.assertEqual(action_catalog.find(self.db,'touch',None,0,True)['total'],0)
        with self.assertRaises(ValueError): action_catalog.key_for('unsupported')


if __name__ == '__main__': unittest.main()
