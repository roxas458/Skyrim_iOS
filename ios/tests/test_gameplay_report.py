import pathlib
import tempfile
import unittest
import sys
sys.path.insert(0,str(pathlib.Path(__file__).parents[1]/"tools"))
import gameplay_report as gr
class Tests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.addCleanup(self.tmp.cleanup)
        self.path=pathlib.Path(self.tmp.name)/"events"
        self.rows=[(i,k,1,0) for i,k in enumerate(gr.PHASES)]
        self.rows += [(10,"create_device",1,0),(20,"first_present",1,0),(100,"background",1,0),(200,"foreground",1,0),(600020,"present_totals",18000,0)]
    def report(self,rows,checks=None):
        self.path.write_text("skyrim-ios-gameplay-v1\n"+"".join("\t".join(map(str,row))+"\n" for row in rows))
        return gr.summarize(self.path,checks or {})
    def test_present_is_not_gameplay(self):
        self.assertEqual(self.report(self.rows)["status"],"not_verified")
    def test_complete_example(self):
        self.assertEqual(self.report(self.rows,{k:True for k in gr.MANUAL})["status"],"review_ready")
    def test_failed_present(self):
        self.rows[-1]=(600020,"present_totals",17999,1)
        self.assertEqual(self.report(self.rows,{k:True for k in gr.MANUAL})["status"],"not_verified")
    def test_missing_phase(self):
        self.rows.pop(2)
        self.assertEqual(self.report(self.rows,{k:True for k in gr.MANUAL})["status"],"not_verified")
    def test_short_session(self):
        self.rows[-1]=(2000,"present_totals",120,0)
        self.assertEqual(self.report(self.rows,{k:True for k in gr.MANUAL})["status"],"not_verified")
if __name__=="__main__":unittest.main()
